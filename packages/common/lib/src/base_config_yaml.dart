import 'dart:convert';

import 'package:common/common.dart';
import 'package:file/file.dart';
import 'package:flutter/foundation.dart';
import 'package:nop/utils.dart';
import 'package:yaml/yaml.dart';
import 'package:yaml_writer/yaml_writer.dart';

File get configYaml {
  final configDir = fs.currentDirectory
      .childDirectory(G.appSubPath)
      .childDirectory('clash_config');
  return configDir.childFile('config.yaml').absolute;
}

Future<void> syncConfigDotYaml(Profile profile) async {
  final path = profile.filePath;
  if (path != configYaml.path) {
    try {
      var data = await profile.getConfigData();
      await compute((_) async {
        await configYaml.writeAsString(YamlWriter().write(data));
      }, null);
    } catch (e) {
      Log.e(e);
    }
  }
}

Map<String, dynamic> yamlToJson(String yaml) {
  final v = loadYaml(yaml);
  final v1 = jsonEncode(v);
  return jsonDecode(v1);
}

Future<String> initConfigPath(Future Function(Profile profile) download) async {
  final current = BaseConfig.currentProfileData.read();

  final file = configYaml;
  final configDir = file.parent;
  if (!await fs.currentDirectory.childFile(current.filePath).exists()) {
    await download(current);
  }

  final data = await current.getConfigData();

  try {
    if (!await file.exists()) {
      await file.create(recursive: true);
    }
    final newYaml = YamlWriter().write(data);
    final fileYaml = await file.readAsString();
    if (newYaml != fileYaml) {
      await file.writeAsString(newYaml);
    }
  } catch (e) {
    Log.e('error: $e');
  }

  return configDir.path;
}

Future<Map<String, dynamic>> getConfigMap(String path) async {
  final file = fs.currentDirectory.childFile(path);

  var data = <String, dynamic>{};
  if (await file.exists()) {
    data = yamlToJson(await file.readAsString());
  }
  return data;
}
