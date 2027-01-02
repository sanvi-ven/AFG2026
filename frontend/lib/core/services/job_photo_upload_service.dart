import 'dart:convert';
import 'dart:math';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';

import '../config/app_config.dart';
import '../../shared/widgets/app_selection.dart';

/// uploads before/after job-completion photos through the backend, which
/// forwards them to Cloudinary (the Cloudinary API secret can't live in the
/// Flutter client, so this can't upload directly the way Firebase Storage
/// used to)
class JobPhotoUploadService {
  JobPhotoUploadService._();

  static final ImagePicker _picker = ImagePicker();
  static final Random _random = Random();

  static String _uniqueFileName() {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final suffix = _random.nextInt(1 << 31);
    return '${stamp}_$suffix.jpg';
  }

  static Future<String?> _uploadBytes({
    required List<int> bytes,
    required String folder,
    bool requireAuth = true,
  }) async {
    final uri = Uri.parse('${AppConfig.apiBaseUrl}/api/v1/photos/upload');
    final request = http.MultipartRequest('POST', uri)
      ..fields['folder'] = folder
      ..files.add(http.MultipartFile.fromBytes(
        'file',
        bytes,
        filename: _uniqueFileName(),
      ));

    if (requireAuth) {
      final token = await FirebaseAuth.instance.currentUser?.getIdToken();
      if (token != null) {
        request.headers['Authorization'] = 'Bearer $token';
      }
    }

    final streamedResponse = await request.send();
    final response = await http.Response.fromStream(streamedResponse);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Photo upload failed (${response.statusCode}): ${response.body}');
    }
    final decoded = jsonDecode(response.body) as Map<String, dynamic>;
    return decoded['url'] as String?;
  }

  /// ask whether to take a photo or pick from the library. Returns null if
  /// the sheet is dismissed. On a phone browser "Choose from library" opens
  /// the normal photo sheet (camera roll, files, or camera); "Take photo"
  /// goes straight to the camera.
  static Future<ImageSource?> pickPhotoSource(BuildContext context) {
    return showAppSheet<ImageSource>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              minTileHeight: 64,
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('Take photo'),
              onTap: () => Navigator.pop(sheetContext, ImageSource.camera),
            ),
            ListTile(
              minTileHeight: 64,
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Choose from library'),
              onTap: () => Navigator.pop(sheetContext, ImageSource.gallery),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  /// pick one photo ([ImageSource.camera]) or several ([ImageSource.gallery])
  /// and upload each under [folder]. Returns the hosted urls (empty if the
  /// picker was cancelled).
  static Future<List<String>> _pickAndUploadMany({
    required ImageSource source,
    required String folder,
  }) async {
    final List<XFile> picked;
    if (source == ImageSource.gallery) {
      picked = await _picker.pickMultiImage(
        maxWidth: 1600,
        maxHeight: 1600,
        imageQuality: 80,
      );
    } else {
      final one = await _picker.pickImage(
        source: source,
        maxWidth: 1600,
        maxHeight: 1600,
        imageQuality: 80,
      );
      picked = one == null ? const [] : [one];
    }
    final urls = <String>[];
    for (final file in picked) {
      final url = await _uploadBytes(
          bytes: await file.readAsBytes(), folder: folder);
      if (url != null) urls.add(url);
    }
    return urls;
  }

  /// take or pick job photos, then upload them under
  /// job_photos/{workId}/{phase}/. Returns the hosted urls (empty if
  /// cancelled).
  static Future<List<String>> pickAndUpload({
    required String workId,
    required String phase,
    ImageSource source = ImageSource.camera,
  }) {
    return _pickAndUploadMany(
        source: source, folder: 'job_photos/$workId/$phase');
  }

  /// prompt the user to pick an image from their gallery, then upload it
  /// under request_photos/{requestId}/ — gallery (not camera) since this is
  /// used from the public/client-facing "request work" form, not a field crew.
  /// returns the hosted url, or null if the user cancelled the picker
  static Future<String?> pickAndUploadRequestPhoto({required String requestId}) async {
    final picked = await _picker.pickImage(
      source: ImageSource.gallery,
      maxWidth: 1600,
      maxHeight: 1600,
      imageQuality: 80,
    );
    if (picked == null) return null;

    final bytes = await picked.readAsBytes();
    return _uploadBytes(bytes: bytes, folder: 'request_photos/$requestId', requireAuth: false);
  }

  /// take or pick equipment photos (several at once from the library), then
  /// upload them under equipment_photos/{equipmentId}/. Returns the hosted
  /// urls (empty if cancelled).
  static Future<List<String>> pickAndUploadEquipmentPhotos({
    required String equipmentId,
    required ImageSource source,
  }) {
    return _pickAndUploadMany(
        source: source, folder: 'equipment_photos/$equipmentId');
  }

  /// photos taken during a service session, under
  /// equipment_photos/{equipmentId}/service/{recordId}/
  static Future<List<String>> pickAndUploadServicePhotos({
    required String equipmentId,
    required String recordId,
    required ImageSource source,
  }) {
    return _pickAndUploadMany(
        source: source,
        folder: 'equipment_photos/$equipmentId/service/$recordId');
  }
}
