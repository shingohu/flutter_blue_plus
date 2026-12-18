import { BasicMessageChannel, FlutterPluginBinding, MethodCall, MethodChannel, MethodResult,
  Reply, StandardMessageCodec } from '@ohos/flutter_ohos';
import FlutterBluePlusOhosPlugin from './FlutterBluePlusOhosPlugin';

class DataResult implements MethodResult {
  private callback: Reply<Object>;
  private done: boolean = false;
  constructor(callback: Reply<Object>) { this.callback = callback; }
  success(value: Object): void {
    if (this.done) return;
    this.done = true;
    this.callback.reply(value);
  }
  error(code: string, message: string, details: Object | null): void {
    this.success([-1, code, message, details]);
  }
  notImplemented(): void { this.error('transport', 'Unsupported operation', null); }
}

// Keep all events on the same FIFO after the v1 handshake.
export default class BleDataChannel {
  private control: MethodChannel;
  private data: BasicMessageChannel<Object>;
  private enabled: boolean = false;
  private streaming: boolean = false;
  private compact: boolean = false;
  private shortReplies: boolean = false;
  private targets: Map<number, Object[]> = new Map();
  private plugin: FlutterBluePlusOhosPlugin;

  constructor(binding: FlutterPluginBinding, plugin: FlutterBluePlusOhosPlugin) {
    this.plugin = plugin;
    this.control = new MethodChannel(binding.getBinaryMessenger(), 'flutter_blue_plus/methods');
    this.control.setMethodCallHandler(plugin);
    this.data = new BasicMessageChannel<Object>(binding.getBinaryMessenger(), 'flutter_blue_plus/data.v1',
      StandardMessageCodec.INSTANCE);
    this.data.setMessageHandler(this);
  }

  reset(version: number = 0): void {
    this.targets.clear();
    this.shortReplies = version === 4;
    this.compact = this.shortReplies || version === 3;
    this.enabled = false;
    this.streaming = this.compact || version === 2;
  }

  detach(): void {
    this.reset();
    this.control.setMethodCallHandler(null);
    this.data.setMessageHandler(null);
  }

  invokeMethod(name: string, args: Object): void {
    if (!this.enabled) {
      this.control.invokeMethod(name, args);
      return;
    }
    if (name === 'OnCharacteristicReceived' || name === 'OnCharacteristicWritten') {
      const fields = args as Map<string, Object>;
      this.data.send([name === 'OnCharacteristicReceived' ? 1 : 2, fields.get('remote_id'),
        fields.get('primary_service_uuid') ?? null, fields.get('service_uuid'), fields.get('characteristic_uuid'),
        fields.get('instance_id'), fields.get('value'), fields.get('success'), fields.get('error_code'),
        fields.get('error_string')]);
    } else {
      this.data.send([name === 'OnScanResponse' ? 3 : name, args]);
    }
  }

  private expandPacket(message: Object): Object[] {
    if (message instanceof Uint8Array) {
      if (message.length < 2) return [];
      const t = this.targets.get(message[1]);
      if (!t) return [];
      if (message[0] === 1 && message.length === 2) return [1, t[0], t[1], t[2], t[3], t[4]];
      if (message[0] !== 2 || message.length < 3 || message.length > 515 || message[2] > 2) return [];
      return [2, t[0], t[1], t[2], t[3], t[4], message[2] & 1, message[2] >> 1, message.subarray(3)];
    }
    const f = message as Object[];
    if (f[0] === 9 && f.length === 3) {
      const full = f[2] as Object[];
      const op = full[0] as number;
      const slot = f[1] as number;
      if (slot < 0 || slot > 255 || op < 1 || op > 3 || full.length !== (op === 1 ? 6 : 9)) return [];
      this.targets.set(slot, full.slice(1, 6));
      return full;
    }
    if (f[0] === 3 && f.length === 5) {
      const t = this.targets.get(f[1] as number);
      if (!t) return [];
      return [3, t[0], t[1], t[2], t[3], t[4], f[2], f[3], f[4]];
    }
    return f;
  }

  onMessage(message: Object, reply: Reply<Object>): void {
    if (message === 0) {
      this.enabled = true;
      reply.reply(this.shortReplies ? 31 : this.compact ? 15 : this.streaming ? 7 : 3);
      return;
    }
    const frame = this.compact ? this.expandPacket(message) : message as Object[];
    if (frame.length < 3) {
      reply.reply([-1, 'transport', 'Invalid compact packet', null]);
      return;
    }
    const op = frame[0] as number;
    const remote = frame[1] as string;
    const result = new DataResult(reply);
    if (op === 6 && this.streaming && frame.length === 5) {
      const accepted = this.plugin.characteristicManager.appendBurst(remote, frame[2] as number,
        frame[3] as number, frame[4] as Uint8Array[]);
      if (accepted && this.shortReplies &&
        this.plugin.gattCache.bursts.get(remote)?.deferRefill((active: boolean) => result.success(active))) return;
      result.success(accepted);
      return;
    }
    if (op === 4) {
      this.plugin.characteristicManager.cancelBurst(remote, frame[2] as number);
      result.success(true);
      return;
    }
    if ((op !== 1 && op !== 2 && op !== 3) || frame.length !== (op === 1 ? 6 : 9)) {
      result.notImplemented();
      return;
    }
    const args = new Map<string, Object>();
    args.set('remote_id', remote);
    if (frame[2] != null) args.set('primary_service_uuid', frame[2]);
    args.set('service_uuid', frame[3]);
    args.set('characteristic_uuid', frame[4]);
    args.set('instance_id', frame[5]);
    args.set('inline_reply', 1);
    if (this.shortReplies) args.set('short_reply', 1);
    if (op === 2) {
      args.set('write_type', frame[6]);
      args.set('allow_long_write', frame[7]);
      args.set('value', frame[8]);
    }
    if (op === 3) {
      this.plugin.characteristicManager.writeBurst(args, frame[6] as Uint8Array[], frame[7] as number,
        frame[8] as number, result).catch((e: Error) => result.error('writePackets', e.message, null));
      return;
    }
    this.plugin.onMethodCall(new MethodCall(op === 1 ? 'readCharacteristic' : 'writeCharacteristic', args), result);
  }
}
