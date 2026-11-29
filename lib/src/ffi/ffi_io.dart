// Copyright 2026 LiveKit, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'package:livekit_ffi/livekit_ffi.dart' as ffi;

// The telemetry types and calls lib/src/telemetry/telemetry_io.dart uses, re-exported so it
// reaches the core through this file only.
export 'package:livekit_ffi/livekit_telemetry.dart'
    show
        AnswerSentSpanStep,
        AppState,
        AttemptSpanStep,
        AttributeValue,
        AudioOutput,
        AudioRouteChangedDeviceEvent,
        AudioRouteReason,
        BoolAttributeValue,
        CaptureDevice,
        CaptureFailedDeviceEvent,
        CaptureFailure,
        ConnectSpanName,
        DeviceState,
        DisconnectReason,
        DoubleAttributeValue,
        EngineSpanStep,
        ExportRequest,
        ExportResponse,
        IntAttributeValue,
        JoinRecvSpanStep,
        LogRecord,
        LogSource,
        MemoryPressure,
        NetworkType,
        OfferSentSpanStep,
        PcConnectedSpanStep,
        PcCreatedSpanStep,
        PublishSpanName,
        TelemetryReconnectReason,
        ReconnectSpanName,
        RejectedExportException,
        RetryableExportException,
        RoomConnectedSpanStep,
        RoomIdentity,
        RtcStat,
        Sdk,
        Severity,
        SignalSpanStep,
        SpanName,
        SpanOutcome,
        SpanStep,
        SpanTrack,
        StrAttributeValue,
        TelemetryConfig,
        TelemetryInstrument,
        TelemetryResource,
        ThermalState,
        TrackKind,
        TrackSource,
        WsOpenSpanStep;
export 'package:livekit_ffi/livekit_ffi.dart';

/// Native implementation of [LiveKitFFI]. See `ffi.dart`.
///
/// This is the only file in the SDK that may import the generated bindings:
/// the conditional import in `ffi.dart` keeps it out of web builds.
const bool isAvailable = true;

String buildVersion() => ffi.buildVersion();
