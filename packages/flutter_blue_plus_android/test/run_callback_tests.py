"""Run the actual Android GATT callbacks against minimal JVM test doubles.

Checks current/obsolete GATT identity before shared-cache access and again at
UI dispatch. Uses real method bodies; does not simulate a radio or build the
complete plugin.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[3]
source = (root / "packages/flutter_blue_plus_android/android/src/main/java/com/jmx/flutter_blue_plus/FlutterBluePlusPlugin.java").read_text()
def method(signature):
    start = source.index(signature)
    opening = source.index("{", start)
    depth, end = 1, opening + 1
    while depth:
        if source[end] == "{":
            depth += 1
        elif source[end] == "}":
            depth -= 1
        end += 1
    return source[start:end]

callback = "\n".join(method(signature) for signature in [
    "private final class Transfer implements Result",
    "private static final class CharacteristicIdentity",
    "private static final class NotificationBatch",
    "private static final class CompactFrames",
    "private boolean completeTransfer(",
    "private void abortTransfer(",
    "private void interruptTransfer(",
    "private boolean handleUnexpectedConnectionEvents(",
    "public void onConnectionStateChange(BluetoothGatt gatt,",
    "private synchronized void invokeMethodUIThread(final String method, HashMap<String, Object> data)",
    "private boolean isDuplicateAdvertisement(",
    "public void onServiceChanged(BluetoothGatt gatt)",
    "public void onCharacteristicWrite(BluetoothGatt gatt,",
    "public void onMtuChanged(BluetoothGatt gatt,",
    "public void onReadRemoteRssi(BluetoothGatt gatt,",
    "private void runWithCurrentGatt(",
    "private synchronized void invokeMethodUIThread(final String method, HashMap<String, Object> data, BluetoothGatt gatt)",
])

harness = r'''
import java.util.*;
import java.util.concurrent.Semaphore;
public class AndroidReviewProbe {
    enum LogLevel { DEBUG, ERROR, WARNING }
    static class BluetoothProfile { static final int STATE_CONNECTED = 2, STATE_DISCONNECTED = 0; }
    String hciStatusString(int status) { return "REMOTE"; }
    String connectionStateString(int state) { return "DISCONNECTED"; }
    int bmConnectionStateEnum(int state) { return state == 2 ? 1 : 0; }
    final Map<String,BluetoothGatt> mCurrentlyConnectingDevices = new HashMap<>(), mAutoConnected = new HashMap<>();
    final Map<String,Object> mBondingDevices = new HashMap<>(), mBondingPins = new HashMap<>();
    static class BluetoothDevice { String getAddress() { return "device"; } }
    static class BluetoothGatt {
        static final int GATT_SUCCESS = 0;
        void close() {}
        void disconnect() {}
        BluetoothDevice getDevice() { return new BluetoothDevice(); }
    }
    static class BluetoothGattService { String getUuid() { return "180f"; } }
    interface Result {
        void success(Object value);
        void error(String code, String message, Object details);
        void notImplemented();
    }
    static class BasicMessageChannel {
        interface Reply<T> { void reply(T value); }
    }
    static class android {
        static class os {
            static class SystemClock { static long elapsedRealtime() { return 10; } }
        }
    }
    final Map<BluetoothGatt, Transfer> transfers = new IdentityHashMap<>();
    final List<Byte> submitted = new ArrayList<>();
    String submitWrite(BluetoothGatt gatt, BluetoothGattCharacteristic target, byte[] data, int type) {
        submitted.add(data[0]);
        return null;
    }
    void sendEvent(String name, HashMap<String, Object> event) { methodChannel.invokeMethod(name, event); }
    static class BluetoothGattCharacteristic {
        static final int WRITE_TYPE_NO_RESPONSE = 1;
        String getUuid() { return "2a19"; }
        BluetoothGattService getService() { return new BluetoothGattService(); }
    }
    boolean shortReplies;
    NotificationBatch pendingNotification;
    final Map<BluetoothGatt, Object> lastTargets = new IdentityHashMap<>();
    final Map<String, byte[]> mAdvSeen = new HashMap<>();
    static final byte[] EMPTY_ADV = new byte[0];
    final Map<BluetoothGatt, Map<BluetoothGattCharacteristic, Integer>> mInstanceIds = new IdentityHashMap<>();
    final Map<String, BluetoothGatt> mConnectedDevices = new HashMap<>();
    final Map<String, byte[]> mWriteChr = new HashMap<>();
    final Map<String, Integer> mMtu = new HashMap<>();
    final Semaphore mMethodCallMutex = new Semaphore(1);
    static void acquireMutex(Semaphore mutex) { mutex.acquireUninterruptibly(); }
    final List<HashMap<String, Object>> events = new ArrayList<>();
    class Handler {
        final Queue<Runnable> tasks = new ArrayDeque<>();
        void post(Runnable action) { tasks.add(action); }
        void drain() { while (!tasks.isEmpty()) tasks.remove().run(); }
    }
    final Handler mainHandler = new Handler();
    class Channel {
        void invokeMethod(String name, HashMap<String, Object> event) { events.add(event); }
    }
    final Channel methodChannel = new Channel();
    boolean isLogEnabled(LogLevel level) { return false; }
    void log(LogLevel level, String text) {}
    String uuidStr(String uuid) { return uuid; }
    static String gattErrorString(int status) { return "success"; }
    BluetoothGattService getPrimaryService(BluetoothGatt gatt, BluetoothGattCharacteristic chr) { return null; }
    Integer getInstanceId(BluetoothGatt gatt, BluetoothGattCharacteristic chr, BluetoothGattService service) { return 0; }
    CALLBACK
    static void checkInterruption(String mode, int op) {
        AndroidReviewProbe probe = new AndroidReviewProbe();
        probe.shortReplies = true;
        BluetoothGatt gatt = new BluetoothGatt();
        BluetoothGattCharacteristic target = new BluetoothGattCharacteristic();
        probe.mConnectedDevices.put("device", gatt);
        List<Object> replies = new ArrayList<>();
        Transfer t = probe.new Transfer(op, replies::add);
        t.packets.add(new byte[]{1});
        t.begin(gatt, target);
        String reason = "Disconnected";
        switch (mode) {
            case "local":
                reason = "Local disconnect";
                probe.interruptTransfer(gatt, reason);
                break;
            case "reset":
                reason = "Services changed";
                probe.onServiceChanged(gatt);
                probe.onServiceChanged(gatt);
                if (!probe.completeTransfer(gatt, target, op == 1, new byte[]{1}, 0) ||
                    !probe.transfers.isEmpty() || !probe.mainHandler.tasks.isEmpty())
                    throw new AssertionError("Late callback escaped after service reset");
                break;
            case "detach":
                probe.abortTransfer(gatt);
                if (!replies.equals(List.of(List.of(-1, "transport", "Engine stopped", 0))) ||
                    !probe.transfers.isEmpty()) throw new AssertionError("Engine stop must settle immediately");
                return;
            case "success":
                probe.completeTransfer(gatt, target, op == 1, new byte[]{1}, 0);
                break;
        }
        probe.onConnectionStateChange(gatt, 19, BluetoothProfile.STATE_DISCONNECTED);
        if (!probe.transfers.isEmpty() || !probe.events.isEmpty() || replies.size() != 1)
            throw new AssertionError("Disconnect must release the pending request once before UI delivery");
        if (mode.equals("success")) {
            if (op == 1 ? !(replies.get(0) instanceof byte[]) : !Integer.valueOf(0).equals(replies.get(0)))
                throw new AssertionError("Do not revoke an acknowledged operation");
        } else if (!replies.get(0).equals(List.of(-1, "gattInterrupted", reason, 0))) {
            throw new AssertionError("Unexpected terminal reply: " + replies);
        }
        probe.mainHandler.drain();
        if (probe.events.size() != 1 || !Integer.valueOf(0).equals(probe.events.get(0).get("connection_state")))
            throw new AssertionError("Missing disconnect event");
        BluetoothGatt next = new BluetoothGatt();
        probe.mConnectedDevices.put("device", next);
        Transfer fresh = probe.new Transfer(2, replies::add);
        fresh.begin(next, target);
        probe.onCharacteristicWrite(gatt, target, 0);
        probe.onConnectionStateChange(gatt, 19, BluetoothProfile.STATE_DISCONNECTED);
        probe.mainHandler.drain();
        if (probe.transfers.get(next) != fresh || probe.events.size() != 1 || replies.size() != 1)
            throw new AssertionError("Obsolete disconnect affected new session");
    }

    public static void main(String[] args) {
        for (String mode : List.of("remote", "local", "reset", "detach", "success")) {
            checkInterruption(mode, 1);
            checkInterruption(mode, 2);
        }
        System.out.println("PASS: single GATT interruption, service reset, detach and reconnect");
        AndroidReviewProbe probe = new AndroidReviewProbe();
        BluetoothGatt oldGatt = new BluetoothGatt(), nextGatt = new BluetoothGatt();
        probe.mConnectedDevices.put("device", nextGatt);
        byte[] adv = {1};
        if (probe.isDuplicateAdvertisement("device", adv) ||
            !probe.isDuplicateAdvertisement("device", new byte[]{1}) ||
            probe.isDuplicateAdvertisement("other", adv)) throw new AssertionError("Advertisement equality");
        adv[0] = 2;
        if (probe.isDuplicateAdvertisement("device", adv) ||
            probe.isDuplicateAdvertisement("device", null) ||
            !probe.isDuplicateAdvertisement("device", new byte[0])) throw new AssertionError("Advertisement snapshot");

        probe.mInstanceIds.put(nextGatt, new IdentityHashMap<>());
        probe.onServiceChanged(oldGatt);
        if (!probe.mInstanceIds.containsKey(nextGatt)) throw new AssertionError("Obsolete reset");
        probe.onServiceChanged(nextGatt);
        if (!probe.mInstanceIds.isEmpty()) throw new AssertionError("Service change must expire instance IDs");
        String key = "device::180f:2a19:0";
        probe.mWriteChr.put(key, new byte[] { 2 }); // New connection's pending write.
        probe.onCharacteristicWrite(oldGatt, new BluetoothGattCharacteristic(), 0);
        if (!probe.mWriteChr.containsKey(key) || !probe.events.isEmpty()) {
            throw new AssertionError("Old GATT must not consume a new pending write");
        }
        probe.onMtuChanged(oldGatt, 512, 0);
        if (probe.mMtu.containsKey("device")) throw new AssertionError("Old GATT changed MTU");
        probe.onReadRemoteRssi(oldGatt, -50, 0);
        if (!probe.mainHandler.tasks.isEmpty()) throw new AssertionError("Obsolete data was queued");

        // Callback was current when handled, but becomes obsolete before UI delivery.
        probe.onCharacteristicWrite(nextGatt, new BluetoothGattCharacteristic(), 0);
        probe.mConnectedDevices.put("device", oldGatt);
        probe.mainHandler.drain();
        if (!probe.events.isEmpty()) throw new AssertionError("Obsolete queued event escaped");

        probe.mWriteChr.put(key, new byte[] { 3 });
        probe.onCharacteristicWrite(oldGatt, new BluetoothGattCharacteristic(), 0);
        probe.onMtuChanged(oldGatt, 247, 0);
        probe.onReadRemoteRssi(oldGatt, -42, 0);
        probe.mainHandler.drain();
        if (probe.events.size() != 3 || probe.mWriteChr.containsKey(key) ||
            ((byte[]) probe.events.get(0).get("value"))[0] != 3 || probe.mMtu.get("device") != 247) {
            throw new AssertionError("Current callbacks must still update caches and deliver responses");
        }
        List<Object> replies = new ArrayList<>();
        BluetoothGattCharacteristic target = new BluetoothGattCharacteristic();
        Transfer read = probe.new Transfer(1, replies::add);
        read.begin(oldGatt, target);
        if (probe.completeTransfer(oldGatt, target, false, null, 0) ||
            probe.completeTransfer(oldGatt, new BluetoothGattCharacteristic(), true, adv, 0) ||
            !probe.completeTransfer(oldGatt, target, true, adv, 0) || replies.size() != 1 ||
            !probe.transfers.isEmpty()) throw new AssertionError("Correlated direct read");
        Transfer write = probe.new Transfer(2, replies::add);
        write.packets.add(adv);
        write.begin(oldGatt, target);
        probe.onCharacteristicWrite(oldGatt, target, 5);
        if (!replies.get(1).equals(Arrays.asList(0, adv, 5, "success"))) throw new AssertionError("Write status");
        probe.shortReplies = true;
        Transfer shortRead = probe.new Transfer(1, replies::add);
        shortRead.begin(oldGatt, target);
        probe.completeTransfer(oldGatt, target, true, adv, 0);
        if (replies.get(2) != adv) throw new AssertionError("Raw read bytes");
        Transfer shortWrite = probe.new Transfer(2, replies::add);
        shortWrite.packets.add(adv);
        shortWrite.begin(oldGatt, target);
        probe.onCharacteristicWrite(oldGatt, target, 0);
        if (!Integer.valueOf(0).equals(replies.get(3))) throw new AssertionError("Write ack");
        Transfer failed = probe.new Transfer(2, replies::add);
        failed.packets.add(adv);
        failed.begin(oldGatt, target);
        probe.onCharacteristicWrite(oldGatt, target, 5);
        if (!replies.get(4).equals(Arrays.asList(0, adv, 5, "success"))) throw new AssertionError("Error details");
        for (int fail : new int[]{0, 7}) {
            Transfer burst = probe.new Transfer(3, replies::add);
            burst.packets.addAll(Arrays.asList(new byte[]{1}, new byte[]{2}, new byte[]{3}));
            burst.deadline = 100;
            burst.begin(oldGatt, target);
            probe.submitted.clear();
            probe.onCharacteristicWrite(nextGatt, target, 0);
            if (!probe.submitted.isEmpty()) throw new AssertionError("Stale GATT advanced queue");
            probe.onCharacteristicWrite(oldGatt, target, 0);
            probe.onCharacteristicWrite(oldGatt, target, fail);
            if (fail == 0) probe.onCharacteristicWrite(oldGatt, target, 0);
            if (!probe.submitted.equals(fail == 0 ? Arrays.asList((byte)2, (byte)3) : Arrays.asList((byte)2)) ||
                !probe.transfers.isEmpty() ||
                !replies.get(replies.size()-1).equals(Arrays.asList(3, fail == 0 ? 3 : 1, fail, "success")))
                throw new AssertionError("Burst completion / stop on error");
        }
        Transfer live = probe.new Transfer(3, replies::add);
        live.packets.add(adv);
        live.deadline = 100;
        live.id = 23;
        live.begin(oldGatt, target);
        if (live.append(99, 1, List.of(adv), 20) || live.append(23, 2, List.of(adv), 20) ||
            live.append(23, 1, List.of(adv, new byte[21]), 20) ||
            live.append(23, 1, Collections.nCopies(32, adv), 20) ||
            !live.append(23, 1, List.of(new byte[]{42}), 20)) throw new AssertionError("Append checks");
        probe.submitted.clear();
        probe.onCharacteristicWrite(oldGatt, target, 0);
        if (!probe.submitted.equals(List.of((byte)42))) throw new AssertionError("Live append");
        probe.onCharacteristicWrite(oldGatt, target, 0);
        if (!replies.get(replies.size()-1).equals(Arrays.asList(3, 2, 0, "success")))
            throw new AssertionError("Combined completion");
        for (int stop : new int[]{0, 1, 2, 3}) {
            Transfer paced = probe.new Transfer(3, replies::add);
            paced.packets.addAll(Collections.nCopies(4, new byte[]{1}));
            List<Object> signals = new ArrayList<>();
            if (paced.deferRefill(signals::add)) throw new AssertionError("Short queue must not wait");
            paced.packets.addAll(Collections.nCopies(2, new byte[]{2}));
            paced.deadline = stop == 3 ? 1 : 100;
            paced.begin(oldGatt, target);
            if (!paced.deferRefill(signals::add)) throw new AssertionError("Missing refill backpressure");
            if (stop == 1) probe.abortTransfer(oldGatt);
            else if (stop == 2) probe.onCharacteristicWrite(oldGatt, target, 5);
            else {
                probe.onCharacteristicWrite(oldGatt, target, 0);
                if (stop == 0) {
                    if (!signals.isEmpty()) throw new AssertionError("Refill released early");
                    probe.onCharacteristicWrite(oldGatt, target, 0);
                    if (!signals.equals(List.of(true))) throw new AssertionError("Refill threshold");
                    for (int i=0; i<4; i++) probe.onCharacteristicWrite(oldGatt, target, 0);
                }
            }
            if (!signals.equals(List.of(stop == 0)) || !probe.transfers.isEmpty())
                throw new AssertionError("One refill response per admission");
        }
        System.out.println("PASS: live queue refill on progress, cancel, failure and deadline");
        CharacteristicIdentity id = new CharacteristicIdentity(new HashMap<>(), 1);
        NotificationBatch batch = new NotificationBatch(id, adv);
        if (!batch.frame("device").get(0).equals(5) ||
            batch.append(new CharacteristicIdentity(new HashMap<>(), 1), adv))
            throw new AssertionError("Mixed identity");
        for (int n = 1; n < 16; n++) if (!batch.append(id, new byte[]{(byte)n})) throw new AssertionError();
        if (batch.append(id, adv) || !batch.frame("device").get(0).equals(7) ||
            batch.values.size() != 16 || batch.values.get(15)[0] != 15) throw new AssertionError("Notification window");
        CompactFrames compact = new CompactFrames();
        List<?> full = Arrays.asList(1, "dev", null, "180f", "2a19", 7);
        if (compact.expand(Arrays.asList(9, 255, full)) != full ||
            !compact.expand(new byte[]{1,-1}).equals(full)) throw new AssertionError("Read alias");
        List<?> writeFrame = compact.expand(new byte[]{2,-1,2,4,5});
        if (!writeFrame.subList(0, 8).equals(Arrays.asList(2,"dev",null,"180f","2a19",7,0,1)) ||
            !Arrays.equals((byte[])writeFrame.get(8), new byte[]{4,5})) throw new AssertionError("Short write");
        if (!compact.expand(Arrays.asList(3,255,"bytes",10,200)).equals(
            Arrays.asList(3,"dev",null,"180f","2a19",7,"bytes",10,200))) throw new AssertionError("Short burst");
        if (((List<?>)compact.notification("dev",batch)).size()!=9 ||
            ((List<?>)compact.notification("dev",batch)).size()!=3) throw new AssertionError("Short group");
        byte[] raw = (byte[])compact.notification("dev", new NotificationBatch(id,new byte[]{42}));
        if (!Arrays.equals(raw,new byte[]{5,0,42})) throw new AssertionError("Short notification");
        compact.clear();
        try {
            compact.expand(new byte[]{1,-1});
            throw new AssertionError("Stale target");
        } catch (IllegalArgumentException expected) {}
        System.out.println("PASS: compact handles, unsigned slots and reset");
        System.out.println("PASS: bounded live append and notification grouping");
        Transfer expired = probe.new Transfer(3, replies::add);
        expired.packets.addAll(Arrays.asList(adv, adv));
        expired.begin(oldGatt, target);
        probe.submitted.clear();
        probe.onCharacteristicWrite(oldGatt, target, 0);
        if (!probe.submitted.isEmpty() || !probe.transfers.isEmpty()) throw new AssertionError("Deadline");
        expired.begin(oldGatt, target);
        probe.onServiceChanged(oldGatt);
        if (!probe.transfers.isEmpty()) throw new AssertionError("Services reset");
        System.out.println("PASS: correlated GATT replies, native queue, deadline and partial failure");
        System.out.println("PASS: obsolete callbacks and queued events are fenced; current write/MTU/RSSI work");
    }
}
'''.replace("CALLBACK", callback)

with tempfile.TemporaryDirectory(prefix="fbp-android-review-") as directory:
    java = Path(directory) / "AndroidReviewProbe.java"
    java.write_text(harness)
    subprocess.run(["javac", str(java)], check=True)
    subprocess.run(["java", "-cp", directory, "AndroidReviewProbe"], check=True)
