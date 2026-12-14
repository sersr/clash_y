import 'dart:io' as io;

import 'package:common/common.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';

/// 每次请求现建一个 Dio：是否走代理按内核状态逐次决定，不想把 adapter 复用到
/// 上一次的配置上。
Dio _createDio({required bool viaProxy}) {
  final dio = Dio(
    BaseOptions(
      // 代理那一步失败要能很快落到直连，别让面板一直等。
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 8),
    ),
  );
  dio.httpClientAdapter = IOHttpClientAdapter(
    createHttpClient: () {
      final client = io.HttpClient();
      // HttpClient 的默认 findProxy 是 findProxyFromEnvironment，会读启动进程
      // 里的 http_proxy/https_proxy。关掉代理后那里指向的端口不再监听，请求
      // 就会 ECONNREFUSED，所以这里显式指定：内核在跑走 mixed-port，否则直连。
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
  /// 取当前 IP。[viaProxy] 为 true 时先经内核 mixed-port 拿代理出口 IP，失败
  /// 再直连兜底；为 false 时直接直连。两条路都不读进程环境的代理变量，所以关
  /// 掉代理也不会去连一个已关闭的端口。
  static Future<IPInfo> getIpInfo({bool viaProxy = false}) async {
    if (viaProxy) {
      if (await _fetch(viaProxy: true) case var info?) return info;
      // 内核刚起、mixed-port 没监听或节点挂了：退回直连，别把面板空着。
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
