// Executes the production managers after TypeScript transpilation with mocked
// OHOS APIs. This checks logic, not ArkTS compilation or real BLE performance.
// FBP_TYPESCRIPT may point to DevEco's bundled typescript/lib/typescript.js.
const assert = require('node:assert/strict');
const { test } = require('node:test');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.FBP_TYPESCRIPT || 'typescript');
const source = path.resolve(__dirname, '../ohos/src/main/ets/components/plugin');

function loadManagers() {
  const modules = new Map();
  const noop = () => {};
  class List extends Array {
    add(value) { this.push(value); }
    get(index) { return this[index]; }
  }
  const mocks = {
    '@ohos/flutter_ohos': {
      BasicMessageChannel: class { setMessageHandler() {} },
      MethodChannel: class { setMethodCallHandler() {} },
      StandardMessageCodec: { INSTANCE: {} },
      MethodCall: class { constructor(method, args) { this.method = method; this.args = args; } },
    },
    '@kit.ConnectivityKit': {
      ble: { GattWriteType: { WRITE: 0, WRITE_NO_RESPONSE: 1 } },
      connection: { getPairState: () => 2, BondState: { BOND_STATE_BONDED: 2 } },
      constant: { ProfileConnectionState: { STATE_DISCONNECTED: 0, STATE_CONNECTED: 2 } },
    },
    '@kit.ArkTS': { List, buffer: require('node:buffer').Buffer },
    '@kit.BasicServicesKit': { deviceInfo: { sdkApiVersion: 20 } },
    '@kit.PerformanceAnalysisKit': {
      hilog: { LogLevel: { DEBUG: 3, INFO: 4, WARN: 5, ERROR: 6, FATAL: 7 },
        isLoggable: () => true,
        debug: noop, info: noop, warn: noop, error: noop, fatal: noop },
    },
    '@ohos.bluetooth.access': { default: { getState: () => 2, BluetoothState: { STATE_ON: 2 } } },
  };
  function load(name) {
    if (mocks[name]) return mocks[name];
    assert.ok(name.startsWith('./'), `Unmocked native import: ${name}`);
    if (modules.has(name)) return modules.get(name).exports;
    const filename = path.join(source, name + '.ets');
    const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
      fileName: filename.replace(/\.ets$/, '.ts'),
      compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS },
    }).outputText;
    const module = { exports: {} };
    modules.set(name, module);
    vm.runInThisContext(`(function(require, module, exports) {${output}\n})`, { filename })(load, module, module.exports);
    return module.exports;
  }
  return load;
}

function deferred() {
  let resolve;
  const promise = new Promise(r => { resolve = r; });
  return { promise, resolve };
}

function fixture() {
  const load = loadManagers();
  const Cache = load('./GattCacheHolder').default;
  const Notify = load('./BleNotifyManager').default;
  const Characteristic = load('./BleCharacteristicManager').default;
  const events = [];
  const cccd = { serviceUuid: '180f', characteristicUuid: '2a19', descriptorUuid: '2902',
    descriptorValue: new ArrayBuffer(2) };
  const characteristic = { serviceUuid: '180f', characteristicUuid: '2a19',
    characteristicValueHandle: 7, characteristicValue: new Uint8Array([42]).buffer,
    descriptors: [cccd], properties: { read: true, write: true, notify: true } };
  const services = [{ serviceUuid: '180f', isPrimary: true, characteristics: [characteristic] }];
  let serviceReads = 0;
  const callbacks = new Map();
  const gatt = {
    getServices: async () => { serviceReads++; return services; },
    readCharacteristicValue: async c => c,
    writeCharacteristicValue: async () => {},
    setCharacteristicChangeNotification: async () => {},
    writeDescriptorValue: async () => {},
    on: (event, callback) => callbacks.set(event, callback),
    off: (event, callback) => { assert.equal(callbacks.get(event), callback); callbacks.delete(event); },
  };
  const plugin = { isDetached: false, gattCache: new Cache(),
    connectionManager: { connectedDevices: new Map([['device', gatt]]) },
    channel: { invokeMethod: (name, data) => events.push({ name, data }) } };
  plugin.notifyManager = new Notify(plugin);
  plugin.characteristicManager = new Characteristic(plugin);
  return { load, plugin, gatt, events, characteristic, services, callbacks,
    serviceReads: () => serviceReads };
}

function result() {
  const replies = [];
  return { replies, success: value => replies.push(['success', value]),
    error: (...args) => replies.push(['error', ...args]) };
}
function request(extra = {}) {
  return { args: new Map(Object.entries({ remote_id: 'device', service_uuid: '180f',
    characteristic_uuid: '2a19', instance_id: 0, ...extra })) };
}

test('GATT operations serialize per device, allow other devices, and recover from rejection', async () => {
  const cache = fixture().plugin.gattCache;
  const gate = deferred();
  const order = [];
  const first = cache.runGatt('a', async () => { order.push('first'); await gate.promise; throw Error('failed'); });
  const failure = assert.rejects(first, /failed/);
  const second = cache.runGatt('a', async () => order.push('second'));
  await cache.runGatt('b', async () => order.push('other'));
  assert.deepEqual(order, ['first', 'other']);
  gate.resolve();
  await Promise.all([failure, second]);
  assert.deepEqual(order, ['first', 'other', 'second']);
  assert.equal(cache.gattLockMap.size, 0, 'completed queues must release device references');
});

test('cache cleanup cannot break a pending GATT queue', async () => {
  const cache = fixture().plugin.gattCache;
  const gate = deferred();
  const order = [];
  const first = cache.runGatt('a', async () => { order.push(1); await gate.promise; });
  await Promise.resolve();
  const second = cache.runGatt('a', async () => order.push(2));
  cache.clearForDevice('a');
  cache.clearAll();
  const third = cache.runGatt('a', async () => order.push(3));
  await Promise.resolve();
  assert.deepEqual(order, [1]);
  gate.resolve();
  await Promise.all([first, second, third]);
  assert.deepEqual(order, [1, 2, 3]);
  assert.equal(cache.gattLockMap.size, 0);
});

test('notification bursts reuse discovered services and preserve payload and identity', async () => {
  const f = fixture();
  f.plugin.gattCache.deviceServicesMap.set('device', f.services);
  f.plugin.notifyManager.registerCharacteristicChangeCallback('device', f.gatt);
  f.plugin.notifyManager.registerCharacteristicChangeCallback('device', f.gatt);
  const callback = f.callbacks.get('BLECharacteristicChange');
  for (let i = 0; i < 100; i++) {
    await callback({ ...f.characteristic, characteristicValue: new Uint8Array([i]).buffer });
  }
  assert.equal(f.serviceReads(), 0);
  assert.equal(f.events.length, 100);
  f.events.forEach(({ name, data }, i) => {
    assert.equal(name, 'OnCharacteristicReceived');
    assert.equal(data.get('remote_id'), 'device');
    assert.equal(data.get('service_uuid'), '180f');
    assert.equal(data.get('characteristic_uuid'), '2a19');
    assert.equal(data.get('instance_id'), 0);
    assert.equal(data.has('primary_service_uuid'), false);
    assert.deepEqual(Array.from(data.get('value')), [i]);
  });
  f.plugin.isDetached = true;
  await callback(f.characteristic);
  assert.equal(f.events.length, 100);
  f.plugin.notifyManager.unregisterCharacteristicChangeCallback('device', f.gatt);
  assert.equal(f.callbacks.size, 0);
});

test('service reset invalidates notification cache and the next callback reloads it', async () => {
  const f = fixture();
  f.plugin.gattCache.deviceServicesMap.set('device', f.services);
  f.plugin.notifyManager.onCharacteristicReceived('device', f.services,
    { ...f.characteristic, serviceUuid: '1801', characteristicUuid: '2a05' });
  assert.equal(f.events[0].name, 'OnServicesReset');
  assert.equal(f.plugin.gattCache.deviceServicesMap.has('device'), false);
  f.plugin.notifyManager.registerCharacteristicChangeCallback('device', f.gatt);
  await f.callbacks.get('BLECharacteristicChange')(f.characteristic);
  assert.equal(f.serviceReads(), 1);
});

test('devices with identical service UUIDs receive notifications under their own remote ID', async () => {
  const f = fixture();
  let otherCallback;
  const otherGatt = { ...f.gatt, on: (_, callback) => { otherCallback = callback; } };
  f.plugin.connectionManager.connectedDevices.set('other', otherGatt);
  f.plugin.gattCache.deviceServicesMap.set('device', f.services);
  f.plugin.gattCache.deviceServicesMap.set('other', f.services);
  f.plugin.notifyManager.registerCharacteristicChangeCallback('device', f.gatt);
  f.plugin.notifyManager.registerCharacteristicChangeCallback('other', otherGatt);
  await otherCallback(f.characteristic);
  assert.equal(f.events.length, 1);
  assert.equal(f.events[0].data.get('remote_id'), 'other');
  assert.equal(f.serviceReads(), 0);
});

test('native dispatcher returns booleans expected by the Dart adapter', async () => {
  const f = fixture();
  const Dispatcher = f.load('./BleMethodDispatcher').default;
  const dispatcher = new Dispatcher(f.plugin);
  for (const method of ['isSupported', 'setOptions']) {
    const reply = result();
    await dispatcher.onMethodCall({ method, args: new Map() }, reply);
    assert.deepEqual(reply.replies, [['success', true]]);
  }
  let notImplemented = 0;
  await dispatcher.onMethodCall({ method: 'unknown' }, { notImplemented: () => notImplemented++ });
  assert.equal(notImplemented, 1);
});

test('missing CCCD retains the local explicit failure contract', async () => {
  const f = fixture();
  f.characteristic.descriptors = [];
  const reply = result();
  await f.plugin.notifyManager.setNotifyValue(request({ enable: true, force_indications: false }), reply);
  assert.equal(reply.replies.length, 1);
  assert.deepEqual(reply.replies[0], ['error', 'setNotifyValue', 'CCCD descriptor not found', null]);
  assert.equal(f.events.length, 0);
});

test('characteristic writes retain typed subview bytes, failure replies and queue recovery', async () => {
  const f = fixture();
  const value = new Uint8Array([99, 1, 2, 88]).subarray(1, 3);
  let writes = 0;
  f.gatt.writeCharacteristicValue = async c => {
    assert.deepEqual(Array.from(new Uint8Array(c.characteristicValue)), [1, 2]);
    if (++writes === 1) throw { code: 2900099, message: 'injected error' };
  };
  const args = request({ value, write_type: 0, allow_long_write: 0 });
  const failure = result();
  await f.plugin.characteristicManager.writeCharacteristic(args, failure);
  assert.equal(failure.replies[0][0], 'error');
  assert.equal(writes, 1, 'generic GATT errors must not be retried');
  assert.equal(f.events.length, 0);
  const success = result();
  await f.plugin.characteristicManager.writeCharacteristic(args, success);
  assert.deepEqual(success.replies, [['success', true]]);
  assert.equal(f.serviceReads(), 1, 'second write reuses services');
  assert.deepEqual(Array.from(f.events[0].data.get('value')), [1, 2]);
  assert.equal(f.plugin.gattCache.writeChrMap.size, 0);
});

test('scan drops duplicates before parsing and coalesces empty name lookups', async () => {
  const f = fixture();
  const scan = new (f.load('./BleScanManager').default)(f.plugin);
  const item = {deviceId: 'x', deviceName: '', data: new Uint8Array([2, 1, 6]).buffer, rssi: -50};
  let created = 0, closed = 0, formatted = 0;
  const hex = f.load('./HexUtil').default;
  const format = hex.formatHexString;
  hex.formatHexString = bytes => { formatted++; return format.call(hex, bytes); };
  f.load('@kit.ConnectivityKit').ble.createGattClientDevice = () => {
    created++;
    return {getDeviceName: async () => '', close: () => { closed++; }};
  };
  scan.isScanning = true;
  for (let i = 0; i < 100; i++) await scan.onScanResult([item]);
  assert.deepEqual([formatted, created, closed, f.events.length], [1, 1, 1, 1]);
  scan.resetScan();
  scan.isScanning = true;
  scan.scanFiltersMap = new Map([['continuous_updates', true], ['continuous_divisor', 10]]);
  await Promise.all(Array.from({length: 100}, () => scan.onScanResult([item])));
  await scan.onScanResult([item]);
  assert.deepEqual([formatted, created, closed, f.events.length], [12, 2, 2, 12]);
  scan.retryNameAfter.set('x', 0);
  for (let i = 0; i < 10; i++) await scan.onScanResult([item]);
  assert.equal(created, 3);
});

test('late name queries cannot replace an advertised name or emit into the next scan', async () => {
  const f = fixture();
  const scan = new (f.load('./BleScanManager').default)(f.plugin);
  const item = {deviceId: 'x', deviceName: '', data: new Uint8Array([2, 1, 6]).buffer, rssi: -50};
  const gate = deferred();
  f.load('@kit.ConnectivityKit').ble.createGattClientDevice = () => ({
    getDeviceName: () => gate.promise, close() {}
  });
  scan.isScanning = true;
  scan.scanFiltersMap.set('continuous_updates', true);
  const first = scan.onScanResult([item]);
  await scan.onScanResult([{...item, deviceName:'current'}]);
  gate.resolve('old');
  await first;
  assert.equal(f.events.length, 2);
  assert.equal(f.events[1].data.get('advertisements')[0].get('platform_name'), 'current');
  const next = scan.onScanResult([{...item, deviceId: 'y'}]);
  scan.resetScan();
  scan.isScanning = true;
  await next;
  assert.equal(f.events.length, 2);
  assert.equal(scan.nameSeenMap.size, 0);
});

test('notification identity lookup is shared by handle only within a service revision', async () => {
  const f = fixture();
  const shared = f.load('./BleGattShared').default;
  const lookup = shared.getPrimaryService;
  let count = 0;
  shared.getPrimaryService = (...args) => { count++; return lookup(...args); };
  f.plugin.gattCache.deviceServicesMap.set('device', f.services);
  f.plugin.notifyManager.registerCharacteristicChangeCallback('device', f.gatt);
  const callback = f.callbacks.get('BLECharacteristicChange');
  for (let i = 0; i < 100; i++) await callback({...f.characteristic});
  assert.equal(count, 1);
  assert.equal(f.events.length, 100);
  f.plugin.gattCache.invalidateServices('device');
  f.plugin.gattCache.deviceServicesMap.set('device', [{...f.services[0],
    characteristics: [f.characteristic, {...f.characteristic, characteristicValueHandle: 15}]}]);
  await callback({...f.characteristic});
  assert.equal(count, 2);
  assert.equal(f.events.at(-1).data.get('instance_id'), 7);
});

test('burst uses one session, stops on partial failure and honors cancellation', async () => {
  const { plugin, gatt, characteristic, serviceReads } = fixture();
  characteristic.properties.writeNoResponse = true;
  const manager = plugin.characteristicManager;
  const packets = [1, 2, 3].map(n => new Uint8Array([n]));
  const sent = [];
  gatt.writeCharacteristicValue = async (target, type) => {
    assert.equal(type, 1);
    sent.push(new Uint8Array(target.characteristicValue)[0]);
    if (sent.length === 2) throw { code: 123, message: 'rejected' };
  };
  const partial = result();
  await manager.writeBurst(request().args, packets, 1, 1000, partial);
  assert.deepEqual(sent, [1, 2]);
  assert.deepEqual(partial.replies, [['success', [3, 1, 123, 'rejected']]]);
  assert.equal(serviceReads(), 1);
  const stopped = result();
  gatt.writeCharacteristicValue = async () => manager.cancelBurst('device', 2);
  await manager.writeBurst(request().args, packets, 2, 1000, stopped);
  assert.deepEqual(stopped.replies[0][1].slice(0, 3), [3, 1, -1]);
  const good = result();
  gatt.writeCharacteristicValue = async () => {};
  await manager.writeBurst(request().args, packets, 3, 1000, good);
  assert.deepEqual(good.replies, [['success', [3, 3, 0, '']]]);
});

test('v1 read and write return the bytes inline without emitting a second event', async () => {
  const { plugin, events } = fixture();
  const read = result();
  await plugin.characteristicManager.readCharacteristic(request({ inline_reply: 1 }), read);
  assert.deepEqual(read.replies, [['success', [0, new Uint8Array([42]), 0, 'GATT_SUCCESS']]]);
  const write = result();
  const payload = new Uint8Array([9, 8]);
  await plugin.characteristicManager.writeCharacteristic(request({
    inline_reply: 1, value: payload, write_type: 0, allow_long_write: 0
  }), write);
  assert.deepEqual(write.replies, [['success', [0, payload, 0, '']]]);
  assert.equal(events.length, 0);
  assert.equal(plugin.gattCache.writeChrMap.size, 0);
});

test('live appends are contiguous, bounded and fenced by the active token', async () => {
  const { plugin, gatt, characteristic } = fixture();
  characteristic.properties.writeNoResponse = true;
  const manager = plugin.characteristicManager;
  const sent = [];
  const entered = deferred();
  const unblock = deferred();
  gatt.writeCharacteristicValue = async (target) => {
    sent.push(new Uint8Array(target.characteristicValue)[0]);
    entered.resolve();
    await unblock.promise;
  };
  const reply = result();
  const running = manager.writeBurst(request().args, [new Uint8Array([0])], 1, 1000, reply);
  await entered.promise;
  const extra = [1,2].map(n => new Uint8Array([n]));
  assert.equal(manager.appendBurst('device', 2, 1, extra), false);
  assert.equal(manager.appendBurst('device', 1, 1, [new Uint8Array(513)]), false);
  assert.equal(manager.appendBurst('device', 1, 1, extra), true);
  assert.equal(manager.appendBurst('device', 1, 1, extra), false);
  assert.equal(manager.appendBurst('device', 1, 3, Array(30).fill(extra[0])), false);
  unblock.resolve();
  await running;
  assert.deepEqual(sent, [0,1,2]);
  assert.deepEqual(reply.replies, [['success', [3, 3, 0, '']]]);
  assert.equal(manager.appendBurst('device', 1, 3, extra), false);
});

test('a stale write cannot block or remove a new connection with the same token', { timeout: 5000 }, async () => {
  const { plugin, gatt, characteristic } = fixture();
  characteristic.properties.writeNoResponse = true;
  const manager = plugin.characteristicManager;
  const first = deferred(), second = deferred(), a = deferred(), b = deferred();
  gatt.writeCharacteristicValue = async () => { first.resolve(); await a.promise; };
  const stale = result(), current = result();
  const old = manager.writeBurst(request().args, [new Uint8Array([1])], 1, 1000, stale);
  await first.promise;
  plugin.gattCache.clearForDevice('device');
  assert.equal(manager.appendBurst('device', 1, 1, [new Uint8Array([2])]), false);
  plugin.connectionManager.connectedDevices.set('device', {
    ...gatt, writeCharacteristicValue: async () => { second.resolve(); await b.promise; }
  });
  const active = manager.writeBurst(request().args, [new Uint8Array([3])], 1, 1000, current);
  await second.promise;
  a.resolve();
  await old;
  assert.equal(stale.replies[0][1][2], -1);
  assert.equal(manager.appendBurst('device', 1, 1, [new Uint8Array([4])]), true);
  b.resolve();
  await active;
  assert.deepEqual(current.replies, [['success', [3, 2, 0, '']]]);
  assert.equal(plugin.gattCache.bursts.size, 0);
});

test('compact channel restores the entire target, slices headers and resets its slots', async () => {
  const Channel = loadManagers()('./BleDataChannel').default;
  const calls = [];
  const channel = new Channel({ getBinaryMessenger: () => ({}) }, {
    onMethodCall(call, result) { calls.push(call); result.success(true); },
    characteristicManager: {
      async writeBurst(args, packets, token, timeout, result) {
        calls.push({ args, packets, token, timeout });
        result.success([3, packets.length, 0, '']);
      },
    },
  });
  const send = frame => new Promise(reply => channel.onMessage(frame, { reply }));
  assert.equal(await send(0), 3);
  channel.reset(2);
  assert.equal(await send(0), 7);
  channel.reset(3);
  assert.equal(await send(0), 15);
  const read = new Uint8Array([1, 255]);
  assert.equal((await send(read))[0], -1);
  assert.equal(await send([9, 255, [1, 'device', '1801', '180f', '2a19', 7]]), true);
  assert.equal(await send(read), true);
  assert.equal(await send(new Uint8Array([2, 255, 2, 42, 8])), true);
  assert.equal(calls[2].method, 'writeCharacteristic');
  assert.deepEqual(calls[2].args.get('value'), new Uint8Array([42, 8]));
  assert.equal(calls[2].args.get('write_type'), 0);
  assert.equal(calls[2].args.get('allow_long_write'), 1);
  assert.deepEqual(await send([3, 255, [new Uint8Array([11])], 17, 100]), [3, 1, 0, '']);
  assert.equal(calls[3].token, 17);
  assert.equal(calls[3].timeout, 100);
  for (const { args } of calls) {
    assert.equal(args.get('remote_id'), 'device');
    assert.equal(args.get('primary_service_uuid'), '1801');
    assert.equal(args.get('service_uuid'), '180f');
    assert.equal(args.get('characteristic_uuid'), '2a19');
    assert.equal(args.get('instance_id'), 7);
  }
  assert.equal((await send(new Uint8Array([2, 255, 3])))[0], -1);
  channel.reset(3);
  assert.equal((await send(read))[0], -1);
  assert.equal(calls.length, 4);
});

test('short replies include only read bytes or write status after GATT completion', async () => {
  const { load, plugin, gatt, events } = fixture();
  const Channel = load('./BleDataChannel').default;
  const pending = deferred();
  const started = deferred();
  gatt.writeCharacteristicValue = async c => {
    assert.deepEqual(new Uint8Array(c.characteristicValue), new Uint8Array([9, 8]));
    started.resolve();
    await pending.promise;
  };
  plugin.onMethodCall = (call, result) => plugin.characteristicManager[call.method](call, result);
  const channel = new Channel({ getBinaryMessenger: () => ({}) }, plugin);
  const send = frame => new Promise(reply => channel.onMessage(frame, { reply }));
  channel.reset(4);
  assert.equal(await send(0), 31);
  assert.deepEqual(await send([9, 1, [1, 'device', null, '180f', '2a19', 0]]), new Uint8Array([42]));
  let complete = false;
  const write = send(new Uint8Array([2, 1, 0, 9, 8])).then(v => { complete = true; return v; });
  await started.promise;
  assert.equal(complete, false);
  pending.resolve();
  assert.equal(await write, 0);
  assert.equal(events.length, 0);
  assert.equal(plugin.gattCache.writeChrMap.size, 0);
});

test('live refill waits for queue space and settles exactly once on every exit', { timeout: 5000 }, async () => {
  for (const action of ['drain', 'cancel', 'invalidate', 'disconnect', 'detach', 'fail']) {
    const { load, plugin, characteristic, gatt } = fixture();
    characteristic.properties.writeNoResponse = true;
    const Channel = load('./BleDataChannel').default;
    const channel = new Channel({ getBinaryMessenger: () => ({}) }, plugin);
    channel.reset(4);
    const block = deferred(), started = deferred(), third = deferred(), finish = deferred();
    const sent = [];
    gatt.writeCharacteristicValue = async target => {
      sent.push(new Uint8Array(target.characteristicValue)[0]);
      if (sent.length === 1) {
        started.resolve();
        await block.promise;
        if (action === 'fail') throw new Error('radio rejected');
      }
      if (sent.length === 3) { third.resolve(); await finish.promise; }
    };
    const data = n => new Uint8Array([n]);
    const signals = [];
    const reply = { reply: value => signals.push(value) };
    const completed = result();
    const task = plugin.characteristicManager.writeBurst(request().args, [data(0)], 41, 1000, completed);
    await started.promise;
    channel.onMessage([6, 'device', 41, 1, [data(1), data(2), data(3)]], reply);
    assert.deepEqual(signals, [true]);
    channel.onMessage([6, 'device', 41, 4, [data(4), data(5)]], reply);
    assert.deepEqual(signals, [true]);
    if (action === 'cancel') plugin.characteristicManager.cancelBurst('device', 41);
    if (action === 'invalidate') plugin.gattCache.invalidateServices('device');
    if (action === 'disconnect') plugin.gattCache.clearForDevice('device');
    if (action === 'detach') plugin.gattCache.clearAll();
    if (action !== 'drain' && action !== 'fail') assert.deepEqual(signals, [true, false]);
    block.resolve();
    if (action === 'drain') {
      await third.promise;
      assert.deepEqual(signals, [true, true]);
      assert.equal(completed.replies.length, 0);
    }
    finish.resolve();
    await task;
    assert.deepEqual(signals, [true, action === 'drain']);
    assert.equal(completed.replies.length, 1);
    assert.equal(plugin.gattCache.bursts.size, 0);
    assert.deepEqual(sent, action === 'drain' ? [0, 1, 2, 3, 4, 5] : [0]);
  }
});
