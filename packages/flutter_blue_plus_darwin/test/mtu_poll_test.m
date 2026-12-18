// Run with: python3 test/run_native_tests.py
// Compile the production plugin; only the peripheral and channel are faked.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#import "../darwin/flutter_blue_plus_darwin/Sources/flutter_blue_plus_darwin/FlutterBluePlusPlugin.m"
#pragma clang diagnostic pop
#include <math.h>
#include <stdlib.h>

static void expect(BOOL condition, NSString *message)
{
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message.UTF8String);
        exit(1);
    }
}

@interface TestPeripheral : NSObject<NSCopying>
@property(nonatomic) NSUUID *identifier;
@property(nonatomic) NSString *name;
@property(nonatomic) NSArray *services;
@property(nonatomic) CBPeripheralState state;
@property(nonatomic) id delegate;
@property(nonatomic) int mtu;
@property(nonatomic) int slots;
@property(nonatomic) NSMutableArray *sent;
@end

@implementation TestPeripheral
- (NSUInteger)maximumWriteValueLengthForType:(CBCharacteristicWriteType)type { return self.mtu - 3; }
- (BOOL)canSendWriteWithoutResponse { return self.slots > 0; }
- (void)writeValue:(NSData *)value forCharacteristic:(CBCharacteristic *)characteristic type:(CBCharacteristicWriteType)type {
    expect(type == CBCharacteristicWriteWithoutResponse && self.slots > 0, @"flow control");
    [self.sent addObject:value];
    self.slots--;
}
- (id)copyWithZone:(NSZone *)zone { return self; }
@end

@interface TestChannel : NSObject
@property(nonatomic) NSMutableArray<NSDictionary *> *mtuEvents;
@end

@implementation TestChannel
- (void)invokeMethod:(NSString *)method arguments:(id)arguments
{
    if ([method isEqualToString:@"OnMtuChanged"]) {
        [self.mtuEvents addObject:arguments];
    }
}
@end

@interface TestPlugin : FlutterBluePlusPlugin
@end

@implementation TestPlugin
- (int)getMtu:(CBPeripheral *)peripheral
{
    return ((TestPeripheral *)peripheral).mtu;
}
@end

static TestPlugin *makePlugin(void)
{
    TestPlugin *plugin = [TestPlugin new];
    plugin.connectedPeripherals = [NSMutableDictionary new];
    plugin.currentlyConnectingPeripherals = [NSMutableDictionary new];
    plugin.peripheralMtu = [NSMutableDictionary new];
    plugin.peripheralMtuStableTicks = [NSMutableDictionary new];
    plugin.servicesToDiscover = [NSMutableDictionary new];
    plugin.characteristicsToDiscover = [NSMutableDictionary new];
    plugin.instanceIds = [NSMutableDictionary new];
    plugin.discoveryErrors = [NSMutableDictionary new];
    plugin.didWriteWithoutResponse = [NSMutableDictionary new];
    plugin.bursts = [NSMutableDictionary new];
    plugin.writeChrs = [NSMutableDictionary new];
    plugin.writeDescs = [NSMutableDictionary new];
    TestChannel *channel = [TestChannel new];
    channel.mtuEvents = [NSMutableArray new];
    plugin.methodChannel = (FlutterMethodChannel *)channel;
    return plugin;
}

static TestPeripheral *connectPeripheral(TestPlugin *plugin, int mtu)
{
    TestPeripheral *peripheral = [TestPeripheral new];
    peripheral.identifier = [NSUUID UUID];
    peripheral.state = CBPeripheralStateConnected;
    peripheral.mtu = mtu;
    [plugin centralManager:plugin.centralManager didConnectPeripheral:(CBPeripheral *)peripheral];
    return peripheral;
}

static void poll(TestPlugin *plugin, int ticks)
{
    // Fire the real NSTimer deterministically; do not wait on wall-clock time.
    for (int i = 0; i < ticks; i++) {
        [plugin.checkForMtuChangesTimer fire];
    }
}

static NSArray<NSDictionary *> *events(TestPlugin *plugin)
{
    return ((TestChannel *)plugin.methodChannel).mtuEvents;
}

static void disconnectPeripheral(TestPlugin *plugin, TestPeripheral *peripheral)
{
    peripheral.state = CBPeripheralStateDisconnected;
    [plugin centralManager:plugin.centralManager didDisconnectPeripheral:(CBPeripheral *)peripheral error:nil];
}

static void testDelayedNegotiation(void)
{
    TestPlugin *plugin = makePlugin();
    TestPeripheral *peripheral = connectPeripheral(plugin, 23);
    poll(plugin, 25);
    peripheral.mtu = 185;
    poll(plugin, 1);
    expect(events(plugin).count == 2 && [events(plugin).lastObject[@"mtu"] intValue] == 185,
           @"delayed negotiation must still update the MTU after the initial settle window");
    expect(fabs(plugin.checkForMtuChangesTimer.timeInterval - 0.1) < 0.001,
           @"an MTU change must restore fast polling");

    poll(plugin, 25);
    expect(plugin.checkForMtuChangesTimer.valid && plugin.checkForMtuChangesTimer.timeInterval >= 1.0,
           @"a stable connection must retain low-frequency polling");
    expect(events(plugin).count == 2, @"unchanged MTUs must not emit duplicate events");
    peripheral.mtu = 100;
    poll(plugin, 1);
    expect([events(plugin).lastObject[@"mtu"] intValue] == 100,
           @"subsequent MTU changes must also reach Dart");
    [plugin disarmMtuPoll];
    puts("PASS: delayed negotiation and subsequent MTU changes");
}

static void testMultipleConnectionsAndReconnect(void)
{
    TestPlugin *plugin = makePlugin();
    TestPeripheral *first = connectPeripheral(plugin, 23);
    poll(plugin, 25);
    NSTimer *slowTimer = plugin.checkForMtuChangesTimer;
    TestPeripheral *second = connectPeripheral(plugin, 185);
    expect(!slowTimer.valid && fabs(plugin.checkForMtuChangesTimer.timeInterval - 0.1) < 0.001,
           @"a new connection must replace slow polling with fast polling");
    poll(plugin, 1);
    disconnectPeripheral(plugin, second);
    poll(plugin, 25);
    first.mtu = 100;
    poll(plugin, 1);
    expect([events(plugin).lastObject[@"mtu"] intValue] == 100,
           @"disconnecting one device must leave the remaining device observable");

    disconnectPeripheral(plugin, first);
    expect(plugin.checkForMtuChangesTimer == nil, @"the final disconnect must stop polling immediately");
    expect(plugin.peripheralMtu.count == 0 && plugin.peripheralMtuStableTicks.count == 0,
           @"disconnects must clear per-connection MTU state");
    first.state = CBPeripheralStateConnected;
    [plugin centralManager:plugin.centralManager didConnectPeripheral:(CBPeripheral *)first];
    poll(plugin, 1);
    expect(events(plugin).count == 4 && [events(plugin).lastObject[@"mtu"] intValue] == 100,
           @"reconnecting the same peripheral must emit a fresh MTU");
    disconnectPeripheral(plugin, first);
    puts("PASS: multiple connections, final disconnect, and reconnect");
}

static void testAdapterOff(void)
{
    TestPlugin *plugin = makePlugin();
    connectPeripheral(plugin, 185);
    poll(plugin, 25);
    NSTimer *timer = plugin.checkForMtuChangesTimer;
    [plugin disconnectAllDevices:@"adapterTurnOff"];
    expect(plugin.checkForMtuChangesTimer == nil && !timer.valid,
           @"turning off Bluetooth must stop even a slow polling timer immediately");
    expect(plugin.peripheralMtuStableTicks.count == 0, @"adapter shutdown must clear settle state");
    puts("PASS: adapter shutdown");
}

static void testInstanceIdCache(void)
{
    TestPlugin *plugin = makePlugin();
    TestPeripheral *p = connectPeripheral(plugin, 23);
    CBPeripheral *peripheral = (CBPeripheral *)p;
    [plugin completeDiscoveryIfReady:peripheral];
    NSMapTable *cache = plugin.instanceIds[p.identifier];
    expect(cache != nil, @"successful discovery creates the identity index");
    CBMutableCharacteristic *a = [[CBMutableCharacteristic alloc] initWithType:[CBUUID UUIDWithString:@"2a19"]
        properties:CBCharacteristicPropertyRead value:nil permissions:CBAttributePermissionsReadable];
    CBMutableCharacteristic *b = [[CBMutableCharacteristic alloc] initWithType:a.UUID
        properties:CBCharacteristicPropertyRead value:nil permissions:CBAttributePermissionsReadable];
    [cache setObject:@7 forKey:a];
    expect([[plugin getInstanceId:peripheral characteristic:a primaryService:nil] intValue] == 7,
           @"the same object should reuse its instance ID");
    expect([cache objectForKey:b] == nil, @"duplicate UUIDs must not alias");
    [plugin peripheral:peripheral didModifyServices:@[]];
    expect(!plugin.instanceIds[p.identifier], @"modified services expire the index");
    [plugin completeDiscoveryIfReady:peripheral];
    disconnectPeripheral(plugin, p);
    expect(!plugin.instanceIds[p.identifier], @"disconnect expires the index");
    puts("PASS: characteristic identity and cache invalidation");
}

static void testBurst(void)
{
    TestPlugin *plugin = makePlugin();
    TestPeripheral *p = connectPeripheral(plugin, 23);
    p.sent = [NSMutableArray new];
    FBPWriteBurst *burst = [FBPWriteBurst new];
    burst.peripheral = (CBPeripheral *)p;
    burst.token = @17;
    [plugin handleData:@0 reply:^(id result) { expect([result isEqual:@3], @"V1 handshake"); }];
    plugin.streaming = YES;
    [plugin handleData:@0 reply:^(id result) { expect([result isEqual:@7], @"streaming handshake"); }];
    plugin.compactTargets = [NSMutableDictionary new];
    [plugin handleData:@0 reply:^(id result) { expect([result isEqual:@15], @"compact handshake"); }];
    NSArray *full = @[@1, @"dev", NSNull.null, @"180f", @"2a19", @7];
    expect([[plugin expandPacket:@[@9,@255,full]] isEqual:full], @"compact registration");
    uint8_t bytes[] = {2,255,1,0,255};
    NSArray *shortWrite = [plugin expandPacket:[FlutterStandardTypedData typedDataWithBytes:
        [NSData dataWithBytes:bytes length:sizeof(bytes)]]];
    expect([shortWrite[1] isEqual:@"dev"] && [shortWrite[6] isEqual:@1] &&
        [[shortWrite[8] data] length] == 2, @"compact write");
    expect([[plugin expandPacket:@[@3,@255,@[],@4,@100]][5] isEqual:@7], @"compact burst");
    plugin.dataEnabled = NO;
    NSData *a = [@"a" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *b = [@"b" dataUsingEncoding:NSUTF8StringEncoding];
    burst.packets = @[[FlutterStandardTypedData typedDataWithBytes:a],
                      [FlutterStandardTypedData typedDataWithBytes:b]];
    burst.deadline = NSProcessInfo.processInfo.systemUptime + 10;
    __block int replies = 0;
    burst.reply = ^(id result) {
        expect([result isEqual:@[@3, @3, @0, @""]], @"aggregate completion");
        replies++;
    };
    plugin.bursts[p.identifier.UUIDString] = burst;
    p.slots = 1;
    [plugin drainBurst:burst];
    expect(replies == 0 && p.sent.count == 1, @"pause when backpressured");
    NSArray *extra = @[[FlutterStandardTypedData typedDataWithBytes:a]];
    [plugin handleData:@[@6, p.identifier.UUIDString, @18, @2, extra] reply:^(id result) {
        expect([result isEqual:@NO], @"reject stale token");
    }];
    [plugin handleData:@[@6, p.identifier.UUIDString, @17, @2, extra] reply:^(id result) {
        expect([result isEqual:@YES], @"append while paused");
    }];
    [plugin handleData:@[@6, p.identifier.UUIDString, @17, @2, extra] reply:^(id result) {
        expect([result isEqual:@NO], @"prevent duplicate append");
    }];
    p.slots = 2;
    [plugin peripheralIsReadyToSendWriteWithoutResponse:(CBPeripheral *)p];
    expect(replies == 1 && [p.sent isEqual:@[a, b, a]] && !plugin.bursts.count, @"resume in order");
    burst.sent = 0;
    burst.reply = ^(id result) { expect([result[2] intValue] != 0, @"cancel"); replies++; };
    plugin.bursts[p.identifier.UUIDString] = burst;
    [plugin peripheral:(CBPeripheral *)p didModifyServices:@[]];
    expect(replies == 2 && !plugin.bursts.count, @"service reset cancels queued frames");
    disconnectPeripheral(plugin, p);
    puts("PASS: burst pause, readiness and service invalidation");
}

int main(void)
{
    @autoreleasepool {
        testDelayedNegotiation();
        testMultipleConnectionsAndReconnect();
        testAdapterOff();
        testInstanceIdCache();
        testBurst();
    }
    return 0;
}
