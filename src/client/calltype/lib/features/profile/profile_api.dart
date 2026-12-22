import 'dart:typed_data';
import 'package:calltype_core/network/api_client.dart';
import 'package:dio/dio.dart';
import 'profile_types.dart';

class ProfileHead {
  const ProfileHead(this.version, this.id);
  final int version;
  final String? id;
}

class ProfileConflict implements Exception {}

abstract interface class ProfileApi {
  Future<ProfileHead> head();
  Future<void> put(ProfileRecord record);
  Future<void> remove(int version);
  Future<Uint8List> fetch(String id);
}

class HttpProfileApi implements ProfileApi {
  HttpProfileApi(ApiClient api) : _dio = api.transport;
  final Dio _dio;

  @override
  Future<ProfileHead> head() async {
    final data = (await _dio.get<Map<String, dynamic>>(
      '/profile/avatar',
    )).data!;
    final version = data['version'];
    final id = data['id'];
    if (version is! int ||
        version < 0 ||
        version > 9007199254740991 ||
        (id != null && (id is! String || !ProfileCipher.validId(id)))) {
      throw const FormatException('Profile metadata');
    }
    return ProfileHead(version, id as String?);
  }

  @override
  Future<void> put(ProfileRecord record) async {
    try {
      final bytes = record.ciphertext!;
      await _dio.put<void>(
        '/profile/avatar',
        queryParameters: {
          'id': record.grant.avatarId,
          'version': record.grant.version,
        },
        data: Stream.value(bytes),
        options: Options(
          contentType: 'application/octet-stream',
          headers: {Headers.contentLengthHeader: bytes.length},
        ),
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 409) throw ProfileConflict();
      rethrow;
    }
  }

  @override
  Future<void> remove(int version) async {
    try {
      await _dio.delete<void>(
        '/profile/avatar',
        queryParameters: {'version': version},
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 409) throw ProfileConflict();
      rethrow;
    }
  }

  @override
  Future<Uint8List> fetch(String id) async {
    if (!ProfileCipher.validId(id)) throw ArgumentError('Profile object id');
    // Stream, do not buffer an unbounded response before checking its length.
    final response = await _dio.get<ResponseBody>(
      '/avatars/$id',
      options: Options(responseType: ResponseType.stream),
    );
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in response.data!.stream) {
      if (buffer.length + chunk.length > ProfileCipher.maxCipherBytes) {
        throw const FormatException('Profile download size');
      }
      buffer.add(chunk);
    }
    return buffer.takeBytes();
  }
}
