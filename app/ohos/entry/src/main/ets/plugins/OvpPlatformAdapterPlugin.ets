import common from '@ohos.app.ability.common';
import Want from '@ohos.app.ability.Want';
import deviceInfo from '@ohos.deviceInfo';
import window from '@ohos.window';
import picker from '@ohos.file.picker';
import fs from '@ohos.file.fs';
import webview from '@ohos.web.webview';
import {
  AbilityAware,
  AbilityPluginBinding,
  FlutterPlugin,
  FlutterPluginBinding,
  Log,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult
} from '@ohos/flutter_ohos';
import { webLoginCoordinator } from './WebLoginCoordinator';

const TAG = 'OvpPlatformAdapterPlugin';
const CHANNEL_NAME = 'dev.ovp/platform_adapter';
const ALLOWED_SCHEMES: Array<string> = ['http', 'https', 'magnet', 'ed2k', 'rtsp', 'rtmp'];

export default class OvpPlatformAdapterPlugin implements FlutterPlugin, AbilityAware, MethodCallHandler {
  private channel: MethodChannel | null = null;
  private context: common.Context | null = null;
  private abilityBinding: AbilityPluginBinding | null = null;

  getUniqueClassName(): string {
    return TAG;
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.context = binding.getApplicationContext();
    this.channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL_NAME);
    this.channel.setMethodCallHandler(this);
  }

  onDetachedFromEngine(_binding: FlutterPluginBinding): void {
    if (this.channel != null) {
      this.channel.setMethodCallHandler(null);
      this.channel = null;
    }
    this.context = null;
  }

  onAttachedToAbility(binding: AbilityPluginBinding): void {
    this.abilityBinding = binding;
  }

  onDetachedFromAbility(): void {
    this.abilityBinding = null;
  }

  private getAbilityContext(): common.UIAbilityContext | null {
    if (this.abilityBinding != null) {
      return this.abilityBinding.getAbility().context;
    }
    return null;
  }

  private async getMainWindow(): Promise<window.Window | null> {
    const ctx = this.getAbilityContext() ?? this.context;
    if (ctx == null) {
      return null;
    }
    try {
      return await window.getLastWindow(ctx);
    } catch (err) {
      Log.w(TAG, `getLastWindow failed: ${String(err)}`);
      return null;
    }
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case 'isTvDevice':
        result.success(deviceInfo.deviceType === 'tv');
        break;
      case 'setImmersive': {
        const enabled = call.argument('enabled') === true;
        this.handleSetImmersive(enabled, result);
        break;
      }
      case 'setOrientation': {
        const modeArg = call.argument('mode') as Object | null | undefined;
        const mode = typeof modeArg === 'string' ? modeArg : 'unspecified';
        this.handleSetOrientation(mode, result);
        break;
      }
      case 'setSystemBarColor': {
        const colorArg = call.argument('color') as Object | null | undefined;
        const hexColor = typeof colorArg === 'string' ? colorArg : '#00000000';
        this.handleSetSystemBarColor(hexColor, result);
        break;
      }
      case 'pickPluginFiles':
        this.handlePickPluginFiles(result);
        break;
      case 'pickPluginDirectory':
        this.handlePickPluginDirectory(result);
        break;
      case 'openExternalUrl': {
        const urlArg = call.argument('url') as Object | null | undefined;
        const rawUrl = typeof urlArg === 'string' ? urlArg : '';
        this.handleOpenExternalUrl(rawUrl, result);
        break;
      }
      case 'openIsolatedWebLogin':
        this.handleOpenIsolatedWebLogin(call, result);
        break;
      default:
        result.notImplemented();
        break;
    }
  }

  private async handleSetImmersive(enabled: boolean, result: MethodResult): Promise<void> {
    const win = await this.getMainWindow();
    if (win == null) {
      result.success(null);
      return;
    }
    try {
      await win.setWindowLayoutFullScreen(true);
      await win.setWindowSystemBarEnable(enabled ? [] : ['status', 'navigation']);
    } catch (err) {
      Log.w(TAG, `setImmersive failed: ${String(err)}`);
    }
    result.success(null);
  }

  private async handleSetOrientation(mode: string, result: MethodResult): Promise<void> {
    const win = await this.getMainWindow();
    if (win == null) {
      result.success(null);
      return;
    }
    let orientation = window.Orientation.AUTO_ROTATION_RESTRICTED;
    if (mode === 'portrait') {
      orientation = window.Orientation.PORTRAIT;
    } else if (mode === 'landscape') {
      orientation = window.Orientation.AUTO_ROTATION_LANDSCAPE;
    }
    try {
      await win.setPreferredOrientation(orientation);
    } catch (err) {
      Log.w(TAG, `setPreferredOrientation failed: ${String(err)}`);
    }
    result.success(null);
  }

  private async handleSetSystemBarColor(hexColor: string, result: MethodResult): Promise<void> {
    const win = await this.getMainWindow();
    if (win == null) {
      result.success(null);
      return;
    }
    const clean = hexColor.trim();
    const isLightBg = isLightHexColor(clean);
    const contentColor = isLightBg ? '#111827' : '#FFFFFF';
    const props: window.SystemBarProperties = {
      statusBarColor: clean.length > 0 ? clean : '#00000000',
      navigationBarColor: clean.length > 0 ? clean : '#00000000',
      statusBarContentColor: contentColor,
      navigationBarContentColor: contentColor
    };
    try {
      await win.setWindowSystemBarProperties(props);
    } catch (err) {
      Log.w(TAG, `setWindowSystemBarProperties failed: ${String(err)}`);
    }
    result.success(null);
  }

  private async handlePickPluginFiles(result: MethodResult): Promise<void> {
    const ctx = this.getAbilityContext() ?? this.context;
    if (ctx == null) {
      result.success([]);
      return;
    }
    try {
      const options = new picker.DocumentSelectOptions();
      options.fileSuffixFilters = ['.js', '.json', '.zip'];
      const viewPicker = new picker.DocumentViewPicker(ctx);
      const uris = await viewPicker.select(options);
      const destDir = `${ctx.cacheDir}/picked_plugins`;
      if (!fs.accessSync(destDir)) {
        fs.mkdirSync(destDir, true);
      }
      const copiedPaths: Array<string> = [];
      for (let i = 0; i < uris.length; i++) {
        const uri = uris[i];
        const rawName = extractFileName(uri, `plugin_${Date.now()}_${i}.js`);
        const safeName = `${Date.now()}_${i}_${rawName}`;
        const destPath = `${destDir}/${safeName}`;
        let srcFile: fs.File | null = null;
        try {
          srcFile = fs.openSync(uri, fs.OpenMode.READ_ONLY);
          fs.copyFileSync(srcFile.fd, destPath);
          copiedPaths.push(destPath);
        } catch (copyErr) {
          Log.w(TAG, `copy picked file failed (${uri}): ${String(copyErr)}`);
        } finally {
          if (srcFile != null) {
            try {
              fs.closeSync(srcFile);
            } catch (_err) {
              // ignore close failure
            }
          }
        }
      }
      result.success(copiedPaths);
    } catch (err) {
      Log.w(TAG, `pickPluginFiles failed: ${String(err)}`);
      result.success([]);
    }
  }

  private async handlePickPluginDirectory(result: MethodResult): Promise<void> {
    const ctx = this.getAbilityContext() ?? this.context;
    if (ctx == null) {
      result.success(null);
      return;
    }
    try {
      const options = new picker.DocumentSelectOptions();
      options.selectMode = picker.DocumentSelectMode.FOLDER;
      const viewPicker = new picker.DocumentViewPicker(ctx);
      const uris = await viewPicker.select(options);
      result.success(uris.length > 0 ? uris[0] : null);
    } catch (err) {
      Log.w(TAG, `pickPluginDirectory failed: ${String(err)}`);
      result.success(null);
    }
  }

  private async handleOpenExternalUrl(rawUrl: string, result: MethodResult): Promise<void> {
    const trimmed = rawUrl.trim();
    const colonIdx = trimmed.indexOf(':');
    const scheme = colonIdx > 0 ? trimmed.substring(0, colonIdx).toLowerCase() : '';
    if (scheme.length === 0 || !ALLOWED_SCHEMES.includes(scheme)) {
      result.error('INVALID_SCHEME', `Disallowed URL scheme: ${scheme}`, null);
      return;
    }
    const ctx = this.getAbilityContext();
    if (ctx == null) {
      result.success(false);
      return;
    }
    try {
      const want: Want = {
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: trimmed
      };
      await ctx.startAbility(want);
      result.success(true);
    } catch (err) {
      Log.w(TAG, `openExternalUrl failed: ${String(err)}`);
      result.success(false);
    }
  }

  private async handleOpenIsolatedWebLogin(call: MethodCall, result: MethodResult): Promise<void> {
    const urlArg = call.argument('url') as Object | null | undefined;
    const targetUrl = typeof urlArg === 'string' ? urlArg.trim() : '';
    if (!targetUrl.toLowerCase().startsWith('https://')) {
      result.error('INVALID_URL', 'Web login requires an HTTPS URL', null);
      return;
    }
    const titleArg = call.argument('title') as Object | null | undefined;
    const title = typeof titleArg === 'string' ? titleArg : '网页登录';
    const prefixArg = call.argument('urlPrefix') as Object | null | undefined;
    const urlPrefix = typeof prefixArg === 'string' ? prefixArg : '';
    const cookieNamesRaw = call.argument('cookieNames') as Object | null | undefined;
    const cookieNames: Array<string> = [];
    if (Array.isArray(cookieNamesRaw)) {
      for (let i = 0; i < cookieNamesRaw.length; i++) {
        const entry = cookieNamesRaw[i] as Object;
        if (typeof entry === 'string' && entry.length > 0) {
          cookieNames.push(entry);
        }
      }
    }

    const win = await this.getMainWindow();
    if (win == null) {
      result.success(null);
      return;
    }

    try {
      webview.WebCookieManager.clearAllCookiesSync(true);
    } catch (_err) {
      // ignore cookie clear failures
    }

    webLoginCoordinator.setRequest({
      url: targetUrl,
      title: title,
      urlPrefix: urlPrefix,
      cookieNames: cookieNames,
      resolve: (payload: Map<string, Object> | null) => {
        result.success(payload);
      }
    });

    try {
      await win.getUIContext().getRouter().pushUrl({ url: 'pages/WebLoginPage' });
    } catch (err) {
      Log.e(TAG, `Failed to open WebLoginPage: ${String(err)}`);
      webLoginCoordinator.finish(null);
    }
  }
}

function isLightHexColor(hexColor: string): boolean {
  const normalized = hexColor.startsWith('#') ? hexColor.substring(1) : hexColor;
  let rgbHex = normalized;
  if (normalized.length === 8) {
    rgbHex = normalized.substring(2);
  }
  if (rgbHex.length !== 6) {
    return false;
  }
  const r = Number.parseInt(rgbHex.substring(0, 2), 16);
  const g = Number.parseInt(rgbHex.substring(2, 4), 16);
  const b = Number.parseInt(rgbHex.substring(4, 6), 16);
  if (Number.isNaN(r) || Number.isNaN(g) || Number.isNaN(b)) {
    return false;
  }
  const luminance = 0.299 * r + 0.587 * g + 0.114 * b;
  return luminance > 186;
}

function extractFileName(uri: string, fallback: string): string {
  const decoded = decodeURIComponent(uri);
  const slashIdx = decoded.lastIndexOf('/');
  const candidate = slashIdx >= 0 ? decoded.substring(slashIdx + 1) : decoded;
  const cleaned = candidate.replace(/[^a-zA-Z0-9._-]/g, '_');
  return cleaned.length > 0 ? cleaned : fallback;
}
