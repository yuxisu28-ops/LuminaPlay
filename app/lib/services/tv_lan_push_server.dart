import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';

import '../theme/ovp_theme.dart';
import '../widgets/qr_code_view.dart';
import '../widgets/tv_focus.dart';

/// Lightweight pure-Dart HTTP server enabling phone-to-TV plugin URL push and
/// remote search over LAN without fighting a TV remote keyboard.
class TvLanPushServer extends ChangeNotifier {
  TvLanPushServer({
    this.preferredPort = 18888,
    this.bindLoopbackOnly = false,
  });

  final int preferredPort;
  final bool bindLoopbackOnly;

  HttpServer? _server;
  String? _host;
  int? _port;
  String _token = _generatePin();
  String? _lastStatus;
  bool _starting = false;

  Future<String> Function(String url)? onPushPluginUrl;
  Future<String> Function(String query)? onPushSearchQuery;

  bool get isRunning => _server != null;
  bool get isStarting => _starting;
  String? get host => _host;
  int? get port => _port;
  String get token => _token;
  String? get lastStatus => _lastStatus;

  String? get pushUrl {
    if (_server == null || _host == null || _port == null) return null;
    return 'http://$_host:$_port/?token=$_token';
  }

  static String _generatePin() {
    final n = 1000 + Random.secure().nextInt(9000);
    return '$n';
  }

  static Future<String> _discoverLanIp() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      String? fallback;
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (ip.startsWith('192.168.') || ip.startsWith('10.')) {
            return ip;
          }
          if (ip.startsWith('172.')) {
            final parts = ip.split('.');
            final second = parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;
            if (second >= 16 && second <= 31) {
              return ip;
            }
          }
          fallback ??= ip;
        }
      }
      return fallback ?? '127.0.0.1';
    } catch (_) {
      return '127.0.0.1';
    }
  }

  Future<void> start() async {
    if (_server != null || _starting) return;
    _starting = true;
    notifyListeners();
    try {
      final bindAddr = bindLoopbackOnly
          ? InternetAddress.loopbackIPv4
          : InternetAddress.anyIPv4;
      HttpServer server;
      try {
        server = await HttpServer.bind(bindAddr, preferredPort);
      } catch (_) {
        server = await HttpServer.bind(bindAddr, 0);
      }
      _server = server;
      _port = server.port;
      _host = bindLoopbackOnly
          ? InternetAddress.loopbackIPv4.address
          : await _discoverLanIp();
      _token = _generatePin();
      _lastStatus = '等待手机扫码或打开地址…';
      unawaited(_serve(server));
    } catch (err) {
      _lastStatus = '启动局域网服务失败：$err';
    } finally {
      _starting = false;
      notifyListeners();
    }
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    _host = null;
    _port = null;
    if (s != null) {
      await s.close(force: true);
    }
    notifyListeners();
  }

  Future<void> _serve(HttpServer server) async {
    await for (final req in server) {
      try {
        final path = req.uri.path;
        if (req.method == 'GET' && path == '/') {
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.html
            ..write(_buildHtmlPage(req.uri.queryParameters['token'] ?? ''));
          await req.response.close();
          continue;
        }

        if (req.method == 'POST' &&
            (path == '/api/push-plugin' || path == '/api/push-search')) {
          final rawBody = await utf8.decoder.bind(req).join();
          Map<String, Object?> payload;
          try {
            payload = (jsonDecode(rawBody) as Map).cast<String, Object?>();
          } catch (_) {
            await _writeJson(req.response, HttpStatus.badRequest, {
              'ok': false,
              'error': '请求格式无效',
            });
            continue;
          }
          final providedToken = payload['token']?.toString().trim() ?? '';
          if (providedToken != _token) {
            await _writeJson(req.response, HttpStatus.forbidden, {
              'ok': false,
              'error': '配对码不正确，请重新扫描电视上的二维码',
            });
            continue;
          }

          if (path == '/api/push-plugin') {
            final url = payload['url']?.toString().trim() ?? '';
            if (url.isEmpty ||
                !(url.startsWith('http://') || url.startsWith('https://'))) {
              await _writeJson(req.response, HttpStatus.badRequest, {
                'ok': false,
                'error': '请输入有效的 http:// 或 https:// 地址',
              });
              continue;
            }
            _lastStatus = '正在导入：$url';
            notifyListeners();
            try {
              final msg = onPushPluginUrl != null
                  ? await onPushPluginUrl!(url)
                  : '已接收插件地址';
              _lastStatus = msg;
              notifyListeners();
              await _writeJson(req.response, HttpStatus.ok, {
                'ok': true,
                'message': msg,
              });
            } catch (err) {
              _lastStatus = '导入失败：$err';
              notifyListeners();
              await _writeJson(req.response, HttpStatus.internalServerError, {
                'ok': false,
                'error': '$err',
              });
            }
            continue;
          }

          if (path == '/api/push-search') {
            final query = payload['query']?.toString().trim() ?? '';
            if (query.isEmpty) {
              await _writeJson(req.response, HttpStatus.badRequest, {
                'ok': false,
                'error': '搜索关键词不能为空',
              });
              continue;
            }
            _lastStatus = '已收到手机搜片：$query';
            notifyListeners();
            try {
              final msg = onPushSearchQuery != null
                  ? await onPushSearchQuery!(query)
                  : '已在电视端搜索：$query';
              await _writeJson(req.response, HttpStatus.ok, {
                'ok': true,
                'message': msg,
              });
            } catch (err) {
              await _writeJson(req.response, HttpStatus.internalServerError, {
                'ok': false,
                'error': '$err',
              });
            }
            continue;
          }
        }

        await _writeJson(req.response, HttpStatus.notFound, {
          'ok': false,
          'error': 'Not Found',
        });
      } catch (_) {
        try {
          req.response.statusCode = HttpStatus.internalServerError;
          await req.response.close();
        } catch (_) {}
      }
    }
  }

  Future<void> _writeJson(
    HttpResponse response,
    int statusCode,
    Map<String, Object?> data,
  ) async {
    response
      ..statusCode = statusCode
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(data));
    await response.close();
  }

  String _escapeHtml(String input) => input
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');

  String _buildHtmlPage(String initialToken) {
    final safeToken = _escapeHtml(initialToken);
    return '''<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1" />
<title>LuminaPlay TV 手机遥控推送</title>
<style>
  :root { color-scheme: dark; }
  body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif; background: #0f1218; color: #f3f4f6; padding: 18px; }
  .wrap { max-width: 460px; margin: 0 auto; }
  h1 { font-size: 20px; margin: 4px 0 6px; }
  .sub { font-size: 13px; color: #9ca3af; margin: 0 0 18px; }
  .card { background: #191d26; border: 1px solid rgba(255,255,255,0.08); border-radius: 16px; padding: 16px; margin-bottom: 14px; }
  label { display: block; font-size: 13px; font-weight: 600; margin-bottom: 8px; color: #e5e7eb; }
  input { width: 100%; box-sizing: border-box; background: #232836; border: 1px solid rgba(255,255,255,0.12); border-radius: 10px; color: #fff; padding: 11px 12px; font-size: 14px; margin-bottom: 10px; }
  input:focus { outline: none; border-color: #38bdf8; }
  button { width: 100%; background: #38bdf8; color: #052230; border: 0; border-radius: 10px; padding: 11px; font-size: 14.5px; font-weight: 700; cursor: pointer; }
  button:disabled { opacity: 0.55; }
  .msg { font-size: 13px; margin-top: 10px; color: #34d399; word-break: break-all; }
  .err { color: #f87171; }
</style>
</head>
<body>
<div class="wrap">
  <h1>LuminaPlay TV 手机助手</h1>
  <p class="sub">在同一 Wi-Fi 下向电视快速推送插件地址或远程搜片</p>
  <div class="card">
    <label>配对码</label>
    <input id="pin" value="$safeToken" inputmode="numeric" placeholder="输入电视屏幕上的 4 位配对码" />
  </div>
  <div class="card">
    <label>推送插件 / 订阅清单 URL</label>
    <input id="pluginUrl" type="url" placeholder="https://.../manifest.json 或 plugin.js" />
    <button id="btnPlugin" onclick="sendPlugin()">推送并导入到电视</button>
    <div id="pluginMsg" class="msg"></div>
  </div>
  <div class="card">
    <label>手机遥控搜片</label>
    <input id="query" placeholder="输入影片名或关键词" />
    <button id="btnSearch" onclick="sendSearch()">发送到电视搜索</button>
    <div id="searchMsg" class="msg"></div>
  </div>
</div>
<script>
async function post(path, body, btnId, msgId) {
  const btn = document.getElementById(btnId);
  const msg = document.getElementById(msgId);
  btn.disabled = true;
  msg.className = 'msg';
  msg.textContent = '发送中…';
  try {
    const res = await fetch(path, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    });
    const data = await res.json();
    if (data.ok) {
      msg.textContent = data.message || '操作成功';
    } else {
      msg.className = 'msg err';
      msg.textContent = data.error || '操作失败';
    }
  } catch (e) {
    msg.className = 'msg err';
    msg.textContent = '连接失败：' + e;
  } finally {
    btn.disabled = false;
  }
}
function sendPlugin() {
  post('/api/push-plugin', {
    token: document.getElementById('pin').value.trim(),
    url: document.getElementById('pluginUrl').value.trim(),
  }, 'btnPlugin', 'pluginMsg');
}
function sendSearch() {
  post('/api/push-search', {
    token: document.getElementById('pin').value.trim(),
    query: document.getElementById('query').value.trim(),
  }, 'btnSearch', 'searchMsg');
}
</script>
</body>
</html>''';
  }
}

/// Reusable TV modal presenting the live QR code, LAN address, and status.
Future<void> showTvLanPushDialog(
  BuildContext context, {
  required TvLanPushServer server,
}) async {
  await server.start();
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (ctx) => ListenableBuilder(
      listenable: server,
      builder: (_, _) {
        final c = OvpColors.of(ctx);
        final url = server.pushUrl;
        return Dialog(
          backgroundColor: c.surface1,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(color: c.border),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (url != null)
                    QrCodeView(data: url, size: 190)
                  else
                    Container(
                      width: 190,
                      height: 190,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: c.surface2,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: const CircularProgressIndicator(),
                    ),
                  const SizedBox(width: 24),
                  Flexible(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '手机扫码传源 / 搜片',
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '请确保手机与电视连接同一 Wi-Fi，扫码或浏览器打开下方地址即可推送插件 URL 与搜片关键词。',
                          style: TextStyle(
                            fontSize: 13,
                            height: 1.45,
                            color: c.textMuted,
                          ),
                        ),
                        if (url != null) ...[
                          const SizedBox(height: 12),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 9,
                            ),
                            decoration: BoxDecoration(
                              color: c.surface2,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: c.border),
                            ),
                            child: SelectableText(
                              url,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12.5,
                                color: c.accent,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 10),
                        Text(
                          server.lastStatus ?? '等待连接…',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12.5, color: c.textDim),
                        ),
                        const SizedBox(height: 16),
                        OvpFocusable(
                          autofocus: true,
                          borderRadius: 10,
                          focusScale: 1.04,
                          tapToSelect: false,
                          onSelect: () => Navigator.pop(ctx),
                          child: FilledButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: const Text('关闭'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );
}
