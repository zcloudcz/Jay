import 'package:dio/dio.dart';

/// Only interpret structured conflict codes from HTTP 409 responses.
String? conflictCode(Object error) {
  if (error is! DioException || error.response?.statusCode != 409) return null;
  final data = error.response?.data;
  return data is Map && data['code'] is String ? data['code'] as String : null;
}
