import 'dart:io' as io;

import 'package:common/common.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';

/// Creates a fresh Dio per request: whether to use the proxy is decided per call from core state, rather than reusing
/// the adapter with the previous configuration.
Dio _createDio({required bool viaProxy}) {
  final dio = Dio(
    BaseOptions(
      // The proxy attempt must fail fast to direct, so the panel does not hang.
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 8),
    ),
  );
  dio.httpClientAdapter = IOHttpClientAdapter(
    createHttpClient: () {
      final client = io.HttpClient();
      // HttpClient's default findProxy is findProxyFromEnvironment, which reads http_proxy/https_proxy from the
      // launching process. After disabling the proxy, that port is no longer listening and requests
      // fail with ECONNREFUSED, so specify explicitly here: use mixed-port when the core is running, otherwise direct.
      client.findProxy = (_) => viaProxy
          ? 'PROXY 127.0.0.1:${SettingsHive.mixedPort.value}'
          : 'DIRECT';
      return client;
    },
  );
  return dio;
}

class IPInfo {
  String? ip;
  String? city;
  int? cityGeonameId;
  String? region;
  String? regionCode;
  int? regionGeonameId;
  String? district;
  String? districtCode;
  int? districtGeonameId;
  String? country;
  String? countryName;
  int? countryGeonameId;
  bool? isEu;
  String? continent;
  String? continentName;
  int? continentGeonameId;
  String? loc;
  double? latitude;
  double? longitude;
  String? postal;
  String? timezone;
  String? weatherCode;
  int? asn;
  String? asName;
  String? isp;
  String? org;
  String? connectionType;
  String? userType;
  bool? isAnycast;

  IPInfo({
    this.ip,
    this.city,
    this.cityGeonameId,
    this.region,
    this.regionCode,
    this.regionGeonameId,
    this.district,
    this.districtCode,
    this.districtGeonameId,
    this.country,
    this.countryName,
    this.countryGeonameId,
    this.isEu,
    this.continent,
    this.continentName,
    this.continentGeonameId,
    this.loc,
    this.latitude,
    this.longitude,
    this.postal,
    this.timezone,
    this.weatherCode,
    this.asn,
    this.asName,
    this.isp,
    this.org,
    this.connectionType,
    this.userType,
    this.isAnycast,
  });

  factory IPInfo.fromJson(Map<String, dynamic> json) {
    return IPInfo(
      ip: json["ip"] as String?,
      city: json["city"] as String?,
      cityGeonameId: (json["city_geoname_id"] as num?)?.toInt(),
      region: json["region"] as String?,
      regionCode: json["region_code"] as String?,
      regionGeonameId: (json["region_geoname_id"] as num?)?.toInt(),
      district: json["district"] as String?,
      districtCode: json["district_code"] as String?,
      districtGeonameId: (json["district_geoname_id"] as num?)?.toInt(),
      country: json["country"] as String?,
      countryName: json["country_name"] as String?,
      countryGeonameId: (json["country_geoname_id"] as num?)?.toInt(),
      isEu: json["is_eu"] as bool?,
      continent: json["continent"] as String?,
      continentName: json["continent_name"] as String?,
      continentGeonameId: (json["continent_geoname_id"] as num?)?.toInt(),
      loc: json["loc"] as String?,
      latitude: (json["latitude"] as num?)?.toDouble(),
      longitude: (json["longitude"] as num?)?.toDouble(),
      postal: json["postal"] as String?,
      timezone: json["timezone"] as String?,
      weatherCode: json["weather_code"] as String?,
      asn: (json["asn"] as num?)?.toInt(),
      asName: json["as_name"] as String?,
      isp: json["isp"] as String?,
      org: json["org"] as String?,
      connectionType: json["connection_type"] as String?,
      userType: json["user_type"] as String?,
      isAnycast: json["is_anycast"] as bool?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      "ip": ip,
      "city": city,
      "city_geoname_id": cityGeonameId,
      "region": region,
      "region_code": regionCode,
      "region_geoname_id": regionGeonameId,
      "district": district,
      "district_code": districtCode,
      "district_geoname_id": districtGeonameId,
      "country": country,
      "country_name": countryName,
      "country_geoname_id": countryGeonameId,
      "is_eu": isEu,
      "continent": continent,
      "continent_name": continentName,
      "continent_geoname_id": continentGeonameId,
      "loc": loc,
      "latitude": latitude,
      "longitude": longitude,
      "postal": postal,
      "timezone": timezone,
      "weather_code": weatherCode,
      "asn": asn,
      "as_name": asName,
      "isp": isp,
      "org": org,
      "connection_type": connectionType,
      "user_type": userType,
      "is_anycast": isAnycast,
    };
  }
}

abstract final class IpAddr {
  /// Gets the current IP. When [viaProxy] is true, first fetch the proxy egress IP through the core's mixed-port, then
  /// fall back to direct on failure; when false, go direct. Neither path reads proxy env vars, so disabling
  /// the proxy never connects to a closed port.
  static Future<IPInfo> getIpInfo({bool viaProxy = false}) async {
    if (viaProxy) {
      if (await _fetch(viaProxy: true) case var info?) return info;
      // Core just started, mixed-port not listening, or node down: fall back to direct instead of leaving the panel blank.
    }
    return await _fetch(viaProxy: false) ?? IPInfo();
  }

  static Future<IPInfo?> _fetch({required bool viaProxy}) {
    return wrap<IPInfo?>(() async {
      final resp = await _createDio(viaProxy: viaProxy).get(
        'https://ip-info.com/json',
        options: Options(contentType: Headers.jsonContentType),
      );

      if (resp.data case final Map<String, dynamic> json) {
        return IPInfo.fromJson(json);
      }
      return null;
    });
  }
}
