import 'package:flutter/services.dart';

/// Keeps a user-triggered manual backup active if another app is opened.
/// The Flutter backup engine remains the sole uploader; this service only
/// raises the Android process priority and shows a progress notification.
class ActiveUploadService {
  static const _channel = MethodChannel('cloud_photo_vault/active_upload');

  static Future<void> start({required String destination}) =>
      _channel.invokeMethod<void>('start', {'destination': destination});

  static Future<void> progress({
    required int done,
    required int total,
    required int uploaded,
    required String destination,
  }) => _channel.invokeMethod<void>('progress', {
    'done': done,
    'total': total,
    'uploaded': uploaded,
    'destination': destination,
  });

  static Future<void> finish({
    required String title,
    required String detail,
  }) => _channel.invokeMethod<void>('finish', {
    'title': title,
    'detail': detail,
  });
}
