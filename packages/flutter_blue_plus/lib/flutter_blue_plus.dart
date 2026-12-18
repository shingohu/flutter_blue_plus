// Copyright 2017-2023, Charles Weinberger
// All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus_platform_interface/ble_transport.dart';
import 'package:flutter_blue_plus_permission/flutter_blue_plus_permission.dart';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';

import 'src/packet_decoder_web.dart' if (dart.library.io) 'src/packet_decoder.dart' as packet_decoder;

export 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart'
    show DeviceIdentifier, Guid, LogLevel, PhySupport;

part 'src/bluetooth_characteristic.dart';
part 'src/bluetooth_write_session.dart';
part 'src/bluetooth_descriptor.dart';
part 'src/bluetooth_device.dart';
part 'src/bluetooth_events.dart';
part 'src/bluetooth_service.dart';
part 'src/bluetooth_utils.dart';
part 'src/version.dart';
part 'src/flutter_blue_plus.dart';
part 'src/mutex_factory.dart';
part 'src/utils.dart';
