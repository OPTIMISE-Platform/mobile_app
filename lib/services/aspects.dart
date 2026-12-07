/*
 * Copyright 2022 InfAI (CC SES)
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 *  Unless required by applicable law or agreed to in writing, software
 *  distributed under the License is distributed on an "AS IS" BASIS,
 *  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 *  See the License for the specific language governing permissions and
 *  limitations under the License.
 */

import 'package:dio/dio.dart';
import 'package:mobile_app/shared/conditional_get.dart';
import 'package:mobile_app/shared/dio_status.dart';
import 'package:mobile_app/models/aspect.dart';
import 'package:mobile_app/shared/metadata_cache.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/dio_factory.dart';
import 'package:mobile_app/services/auth.dart';

class AspectsService {
  static String get uri =>
      '${Settings.getApiUrl() ?? 'localhost'}/device-repository/aspects';

  static Future<List<Aspect>> getAspects(
      {Duration maxAge = metadataMaxAge,
      void Function(DateTime storedAt)? serveStale}) async {
    return loadMetadataCached('aspects', _fetchRaw, Aspect.fromJson,
        maxAge: maxAge, serveStale: serveStale);
  }

  static Future<MetadataFetch> _fetchRaw(MetadataValidator? validator) async {
    final headers = await Auth().getHeaders();
    // Uncached dio — persisted via MetadataCache (Isar) instead of Hive.
    final dio = await DioFactory.create(DioConfig.standard);
    final requestUri = Uri.parse(uri);
    final Response<List<dynamic>?> resp;
    try {
      resp = await dio.getUri<List<dynamic>?>(requestUri,
          options: conditionalOptions(headers, requestUri, validator));
    } on DioException catch (e) {
      checkReadStatus(e, uri);
      rethrow;
    }
    if (resp.statusCode == 304) return const NotModified();
    return Fetched(resp.data ?? [], validatorOf(resp));
  }

  static bool isAvailable() => ApiAvailableService().isAvailable(uri);
}
