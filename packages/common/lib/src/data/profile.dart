part of '_g.dart';

extension ProfileExt on Profile {
  String get filePath {
    if (url case var url?) {
      return G.getCacheFile(url).path;
    }
    return '';
  }

  Future<Map<String, dynamic>> getConfigData() async {
    final data = await _getConfigData();
    Log.w(configYaml.path);
    _updateProfileData(data);
    return data;
  }

  Future<Map<String, dynamic>> _getConfigData() async {
    Map<String, dynamic> data = {};
    try {
      final script = SettingsHive.getScript(scriptId)?.script;

      final file = filePath;
      final res = await compute((_) async {
        Map<String, dynamic> data = await getConfigMap(file);
        if (script == null) return data;
        return _runScript(script, data);
      }, null);

      return res;
    } catch (e, s) {
      Log.e('$e\n$s');
      return data;
    }
  }

  /// Runs the profile script on [data] and returns the config it produced.
  ///
  /// The contract every surface follows: the config is the global
  /// `profileConfig`, `main(config)` has to return the config object, and a
  /// JSON string is a mistake rather than a config.
  ///
  /// The service runs the same script in Go when it refreshes a profile; this
  /// copy produces the config the app writes before the service is asked to
  /// refresh.
  static Map<String, dynamic> _runScript(
    String script,
    Map<String, dynamic> data,
  ) {
    final js = JSInterpreter();
    js.setGlobal('profileConfig', data);
    js.eval(script);

    final value = js.evalToDart('main(profileConfig);');
    if (value == null) {
      throw const FormatException('profile script returned no config');
    }
    // All platforms take the object main() returns; a JSON string is a
    // mistake that must fail here instead of returning a bogus config.
    if (value is! Map) {
      throw FormatException(
        value is String
            ? 'profile script must return the config object, not a JSON string'
            : 'profile script must return a config object, got '
                  '${value.runtimeType}',
      );
    }
    return Map<String, dynamic>.from(value);
  }
}

/// Writes the settings the app owns rather than the subscription.
///
/// The service copies these keys from the config already on disk when it
/// refreshes a profile, so they survive every subscription update. Keep the
/// keys in sync with `overrideKeys` in
/// packages/clash_core/core/internal/profilerefresh/refresh.go.
void _updateProfileData(Map<String, dynamic> data) {
  final unixSocketPath = G.unixSocketPath;

  if (defaultTargetPlatform == .windows) {
    data['external-controller-pipe'] = unixSocketPath;
    data.remove('external-controller-unix');
  } else {
    data.remove('external-controller-pipe');
    data['external-controller-unix'] = unixSocketPath;
  }

  data['log-level'] = SettingsHive.logLevel.value.name;
  data['mixed-port'] = SettingsHive.mixedPort.value;
  data['mode'] = SettingsHive.mode.value.name;
  data['ipv6'] = SettingsHive.ipv6.value;
  data['allow-lan'] = SettingsHive.allowLan.value;
  data['geox-url'] = _defaultGeoXUrls;

  final tun = data['tun'] ??= <String, dynamic>{};
  tun
    ..['enable'] = SettingsHive.tunEnabled.value
    ..['stack'] = SettingsHive.tunStack.value.name
    ..['device'] = 'clashy';

  data['dns'] = defaultDnsConfig();
}

const _geoRulesCdnBaseUrl =
    'https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release';
const _defaultGeoXUrls = <String, String>{
  'geoip': '$_geoRulesCdnBaseUrl/geoip.dat',
  'geosite': '$_geoRulesCdnBaseUrl/geosite.dat',
  'mmdb': '$_geoRulesCdnBaseUrl/geoip.metadb',
  'asn': '$_geoRulesCdnBaseUrl/GeoLite2-ASN.mmdb',
};

Map<String, Object?> defaultDnsConfig() {
  return {
    'enable': true,
    'ipv6': false,
    'enhanced-mode': 'fake-ip',
    'fake-ip-range': '198.18.0.1/16',
    'default-nameserver': ['223.5.5.5', '1.1.1.1'],
    'nameserver': ['223.5.5.5', '1.1.1.1', '119.29.29.29'],
  };
}
