import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_language.dart';
import '../app_update.dart';
import '../core_bridge.dart';
import '../local_store.dart';
import 'app_scope.dart';
import 'modules/module_update_prompt.dart';
import 'widgets/focus_ring.dart';

var _backgroundStarted = false;
var _checked = false;
const _manualCooldown = Duration(seconds: 30);
DateTime? _lastManualCheck;
AppUpdate? _lastManualUpdate;

enum _UpdateChoice { mute, skip, dismiss, download, mirrorDownload }

void startBackgroundStartupTasks(BuildContext context, LocalStore store) {
  if (_backgroundStarted) return;
  _backgroundStarted = true;
  final repository = AppScope.of(context).repository;
  unawaited(repository.updateBundledModules().catchError((_) => false));
  if (store.shareUsage) {
    unawaited(
      currentAppVersion()
          .then((current) => repository.reportUsage(current))
          .catchError((_) {}),
    );
  }
}

Future<void> runStartupChecks(
  BuildContext context,
  LocalStore store, {
  bool checkModules = true,
}) async {
  startBackgroundStartupTasks(context, store);
  await _checkAppUpdateAtStartup(context, store);
  if (checkModules && context.mounted) {
    await checkModuleUpdatesAtStartup(context, store);
  }
}

Future<void> _checkAppUpdateAtStartup(
  BuildContext context,
  LocalStore store,
) async {
  if (_checked) return;
  _checked = true;
  final repository = AppScope.of(context).repository;
  final String current;
  final AppUpdate update;
  try {
    current = await currentAppVersion();
    if (!store.checkUpdates) return;
    final latest = await repository.checkUpdate(current);
    if (latest == null) return;
    update = latest;
  } catch (_) {
    return;
  }
  if (update.version == store.ignoredUpdate || !context.mounted) return;
  final choice = await _askUpdate(context, current, update, manual: false);
  switch (choice) {
    case _UpdateChoice.mute:
      await store.setCheckUpdates(false);
    case _UpdateChoice.skip:
      await store.setIgnoredUpdate(update.version);
    case _UpdateChoice.download:
      if (context.mounted) await _startUpdate(context, update);
    case _UpdateChoice.mirrorDownload:
      if (context.mounted) await _openMirrorDownload(context, update);
    case _UpdateChoice.dismiss || null:
      return;
  }
}

Future<void> checkUpdateManually(BuildContext context) async {
  final repository = AppScope.of(context).repository;
  final messenger = ScaffoldMessenger.of(context);
  final String current;
  final AppUpdate? update;
  try {
    current = await currentAppVersion();
    final last = _lastManualCheck;
    if (last != null && DateTime.now().difference(last) < _manualCooldown) {
      update = _lastManualUpdate;
    } else {
      update = await repository.checkUpdate(current);
      _lastManualCheck = DateTime.now();
      _lastManualUpdate = update;
    }
  } catch (failure) {
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          failure is AppFailure
              ? tr('检查更新失败：{0}', [failure])
              : tr('检查更新失败，请稍后再试'),
        ),
      ),
    );
    return;
  }
  if (update == null) {
    messenger.showSnackBar(SnackBar(content: Text(tr('已是最新版本'))));
    return;
  }
  if (!context.mounted) return;
  final choice = await _askUpdate(context, current, update, manual: true);
  if (!context.mounted) return;
  if (choice == _UpdateChoice.mirrorDownload) {
    await _openMirrorDownload(context, update);
  } else if (choice == _UpdateChoice.download) {
    await _startUpdate(context, update);
  }
}

Future<_UpdateChoice?> _askUpdate(
  BuildContext context,
  String current,
  AppUpdate update, {
  required bool manual,
}) {
  final hasDirect = update.downloadUrl.isNotEmpty;
  return showDialog<_UpdateChoice>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(tr('发现新版本 {0}', [update.version])),
      content: Text(
        manual
            ? tr('当前版本 {0}。', [current])
            : tr('当前版本 {0}。选「不再提醒」后可在设置 › 关于中重新打开检查更新。', [current]),
      ),
      actions: [
        for (final (choice, label) in [
          if (!manual) (_UpdateChoice.mute, tr('不再提醒')),
          if (!manual) (_UpdateChoice.skip, tr('忽略此版本')),
          (_UpdateChoice.dismiss, tr('忽略')),
          if (hasDirect) (_UpdateChoice.download, tr('GitHub 发布页')),
        ])
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () => Navigator.pop(dialogContext, choice),
              child: Text(label),
            ),
          ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(
              dialogContext,
              hasDirect ? _UpdateChoice.mirrorDownload : _UpdateChoice.download,
            ),
            child: Text(hasDirect ? tr('加速下载') : tr('更新')),
          ),
        ),
      ],
    ),
  );
}

/// 优先用更新服务器给出的安装包地址下载，下载完直接拉起安装程序；
/// 服务器没给地址（比如只配了发布页）时退回打开浏览器。
Future<void> _startUpdate(BuildContext context, AppUpdate update) async {
  final link = update.downloadUrl;
  if (link.isEmpty) {
    await _openRelease(context, update.url);
    return;
  }
  final messenger = ScaffoldMessenger.of(context);
  final progress = ValueNotifier<double?>(null);
  BuildContext? dialogContext;
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) {
        dialogContext = context;
        return AlertDialog(
          title: Text('正在下载 ${update.version}'),
          content: ValueListenableBuilder<double?>(
            valueListenable: progress,
            builder: (context, value, _) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LinearProgressIndicator(value: value),
                const SizedBox(height: 12),
                Text(
                  value == null
                      ? '正在连接更新服务器…'
                      : '已下载 ${(value * 100).toStringAsFixed(0)}%',
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
  void closeProgress() {
    final context = dialogContext;
    if (context != null && context.mounted) Navigator.of(context).pop();
  }

  final File file;
  try {
    file = await _downloadPackage(update, (received, total) {
      progress.value = total != null && total > 0
          ? (received / total).clamp(0.0, 1.0)
          : null;
    });
  } catch (failure) {
    closeProgress();
    progress.dispose();
    messenger.showSnackBar(SnackBar(content: Text('下载更新失败：$failure')));
    return;
  }
  closeProgress();
  progress.dispose();
  await _launchInstaller(file, messenger);
}

Future<File> _downloadPackage(
  AppUpdate update,
  void Function(int received, int? total) onProgress,
) async {
  final link = update.downloadUrl;
  if (link.isEmpty) throw const FormatException('没有下载地址');
  final uri = Uri.parse(link);
  final name = uri.pathSegments.isEmpty
      ? 'guoapp-update'
      : uri.pathSegments.last;
  final directory = await _downloadedUpdates();
  await directory.create(recursive: true);
  final target = File('${directory.path}${Platform.pathSeparator}$name');
  if (await target.exists()) await target.delete();
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final response = await (await client.getUrl(uri)).close();
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('HTTP ${response.statusCode}');
    }
    final total = response.contentLength;
    final sink = target.openWrite();
    var received = 0;
    try {
      await for (final chunk in response) {
        received += chunk.length;
        sink.add(chunk);
        onProgress(received, total > 0 ? total : null);
      }
    } finally {
      await sink.close();
    }
    return target;
  } finally {
    client.close(force: true);
  }
}

Future<Directory> _downloadedUpdates() async {
  if (Platform.isAndroid || Platform.isIOS) {
    final temporary = await getTemporaryDirectory();
    return Directory('${temporary.path}${Platform.pathSeparator}updates');
  }
  final downloads = await getDownloadsDirectory();
  if (downloads != null) {
    return Directory(
      '${downloads.path}${Platform.pathSeparator}guoapp-updates',
    );
  }
  final support = await getApplicationSupportDirectory();
  return Directory('${support.path}${Platform.pathSeparator}updates');
}

Future<void> _launchInstaller(
  File file,
  ScaffoldMessengerState messenger,
) async {
  final path = file.path;
  try {
    if (Platform.isAndroid) {
      await const MethodChannel(
        'duanju/device',
      ).invokeMethod<void>('installUpdate', {'path': path});
      return;
    }
    if (Platform.isWindows) {
      if (path.toLowerCase().endsWith('.exe')) {
        await Process.start(path, const [], mode: ProcessStartMode.detached);
        return;
      }
      await Process.run('explorer.exe', ['/select,$path']);
      messenger.showSnackBar(SnackBar(content: Text('便携包已下载：$path')));
      return;
    }
    if (Platform.isMacOS) {
      await Process.run('open', [path]);
      return;
    }
    await _openReleasePath(messenger, path);
  } catch (failure) {
    messenger.showSnackBar(SnackBar(content: Text('更新已下载，但无法自动打开：$path')));
  }
}

Future<void> _openReleasePath(
  ScaffoldMessengerState messenger,
  String path,
) async {
  if (!await launchUrl(Uri.file(path))) {
    messenger.showSnackBar(SnackBar(content: Text('更新已下载：$path')));
    }
  }

Future<void> _openMirrorDownload(BuildContext context, AppUpdate update) async {
  final repository = AppScope.of(context).repository;
  final messenger = ScaffoldMessenger.of(context);
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(tr('正在选择可用镜像…'))));
  try {
    final resolved = await repository.resolveUpdateDownload(update.downloadUrl);
    if (!context.mounted) return;
    messenger.hideCurrentSnackBar();
    await _openRelease(context, resolved);
  } catch (_) {
    if (!context.mounted) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(tr('镜像暂不可用，已改为打开 GitHub 发布页'))));
    await _openRelease(context, update.url);
  }
}

Future<void> _openRelease(BuildContext context, String url) async {
  final opened = await launchUrl(
    Uri.parse(url),
    mode: LaunchMode.externalApplication,
  ).catchError((_) => false);
  if (opened) return;
  await Clipboard.setData(ClipboardData(text: url));
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('无法打开浏览器，链接已复制'))));
  }
}
