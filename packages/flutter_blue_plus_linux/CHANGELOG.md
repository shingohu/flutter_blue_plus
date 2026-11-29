## Unreleased
* Fix duplicate-UUID characteristic routing when BlueZ recreates wrappers.
* Rediscover cached devices on repeat scans, support continuous scan updates, and filter service UUIDs before counting results.
* Complete service discovery from BlueZ events and fail pending discovery on disconnect or removal.
* Share device and characteristic subscriptions, preserve queued notifications on unchanged topology, and clean up removed BlueZ interfaces.
* Share concurrent BlueZ initialization and retry after failure without duplicate listeners.

## 9.0.1
* **[Release]** version bump to publish the updated `flutter_blue_plus_platform_interface: ^9.0.0` dependency

## 9.0.0
* **[Fix]** Linux: improve characteristic `instanceId` resolution when multiple services share the same UUID
* **[Improve]** Linux: remove `rxdart` dependency

## 8.2.2
* **[Release]** version bump for the flutter_blue_plus 2.2.2 release

## 8.0.1
* Add License symlink

## 8.0.0
* Switch to FBP License

## 3.0.2
* Return unknown state if adaptors list empty (#1190)
* Return empty name if adaptors list empty (#1191)
* Return start scan false if adaptors list empty (#1193)
* Return stop scan false if adaptors list empty (#1194)
* Return turn off false if adaptors list empty (#1195)
* Return turn on false if adaptors list empty (#1196)

## 3.0.1
* Implement on turn on response stream (#1174)

## 3.0.0
* Update platform interface version to 3.0.0

## 2.0.0
* Replace void return types with bool return types

## 1.0.0
* Initial release
