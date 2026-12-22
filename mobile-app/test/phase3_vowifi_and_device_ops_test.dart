import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/models/vowifi_models.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/native_bridges.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/core/state/pending_writes.dart';
import 'package:u30air_app/features/comm/comm_page.dart';
import 'package:u30air_app/features/comm/sms_controller.dart';
import 'package:u30air_app/features/comm/vowifi_audio_session.dart';
import 'package:u30air_app/features/comm/vowifi_controller.dart';
import 'package:u30air_app/features/comm/vowifi_panel.dart';
import 'package:u30air_app/features/more/device_ops_controller.dart';
import 'package:u30air_app/features/more/device_ops_page.dart';

part 'parts/phase3/fakes_and_stubs.dart';
part 'parts/phase3/core_suite.dart';
part 'parts/phase3/round2_suite.dart';
part 'parts/phase3/round3_suite.dart';
part 'parts/phase3/round4_suite.dart';
part 'parts/phase3/round5_suite.dart';
part 'parts/phase3/round6_suite.dart';
part 'parts/phase3/round7_r8_suite.dart';
part 'parts/phase3/round9_suite.dart';
part 'parts/phase3/round10_r11_suite.dart';

typedef _Handler = Future<ResponseBody> Function(RequestOptions options);

void main() {
  _registerPhase3CoreTests();
  _registerPhase3Round2Tests();
  _registerPhase3Round3Tests();
  _registerPhase3Round4Tests();
  _registerPhase3Round5Tests();
  _registerPhase3Round6Tests();
  _registerPhase3Round7R8Tests();
  _registerPhase3Round9Tests();
  _registerPhase3Round10R11Tests();
}
