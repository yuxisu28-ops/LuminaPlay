import webview from '@ohos.web.webview';
import url from '@ohos.url';
import { webLoginCoordinator } from '../plugins/WebLoginCoordinator';

@Entry
@Component
struct WebLoginPage {
  private controller: webview.WebviewController = new webview.WebviewController();
  private currentUrl: string = '';
  private urlPrefix: string = '';
  private cookieNames: Array<string> = [];
  private replied: boolean = false;

  @State targetUrl: string = 'about:blank';
  @State titleText: string = '网页登录';

  aboutToAppear(): void {
    const req = webLoginCoordinator.getRequest();
    if (req == null) {
      this.finishAndClose(null);
      return;
    }
    this.targetUrl = req.url;
    this.currentUrl = req.url;
    this.titleText = req.title.length > 0 ? req.title : '网页登录';
    this.urlPrefix = req.urlPrefix;
    this.cookieNames = req.cookieNames;
    try {
      webview.WebCookieManager.clearAllCookiesSync(true);
    } catch (_err) {
      // ignore cookie clear failures on first open
    }
  }

  private collectCookies(pageUrl: string): Array<Map<string, Object>> {
    const out: Array<Map<string, Object>> = [];
    if (!pageUrl.toLowerCase().startsWith('https://')) {
      return out;
    }
    let host = '';
    try {
      host = url.URL.parseURL(pageUrl).hostname.toLowerCase();
    } catch (_err) {
      return out;
    }
    if (host.length === 0) {
      return out;
    }
    let raw = '';
    try {
      raw = webview.WebCookieManager.fetchCookieSync(pageUrl, true);
    } catch (_err) {
      return out;
    }
    if (raw.trim().length === 0) {
      return out;
    }
    const pairs = raw.split(';');
    for (let i = 0; i < pairs.length; i++) {
      const pair = pairs[i];
      const idx = pair.indexOf('=');
      if (idx <= 0) {
        continue;
      }
      const name = pair.substring(0, idx).trim();
      const value = pair.substring(idx + 1).trim();
      if (name.length === 0) {
        continue;
      }
      const item = new Map<string, Object>();
      item.set('name', name);
      item.set('value', value);
      item.set('domain', host);
      item.set('path', '/');
      item.set('hostOnly', true);
      item.set('secure', true);
      item.set('httpOnly', false);
      out.push(item);
    }
    return out;
  }

  private finishAndClose(payload: Map<string, Object> | null): void {
    if (this.replied) {
      return;
    }
    this.replied = true;
    try {
      webview.WebCookieManager.clearAllCookiesSync(true);
    } catch (_err) {
      // ignore cookie clear errors on exit
    }
    webLoginCoordinator.finish(payload);
    try {
      this.getUIContext().getRouter().back();
    } catch (_err) {
      // ignore if router already popped
    }
  }

  private completeWithCurrentUrl(): void {
    const finalUrl = this.currentUrl.toLowerCase().startsWith('https://')
      ? this.currentUrl
      : this.targetUrl;
    const payload = new Map<string, Object>();
    payload.set('finalUrl', finalUrl);
    payload.set('cookies', this.collectCookies(finalUrl));
    this.finishAndClose(payload);
  }

  private checkAutoComplete(finishedUrl: string): void {
    if (!finishedUrl.toLowerCase().startsWith('https://')) {
      return;
    }
    const prefixOk = this.urlPrefix.length === 0 || finishedUrl.startsWith(this.urlPrefix);
    if (!prefixOk || this.cookieNames.length === 0) {
      return;
    }
    const cookies = this.collectCookies(finishedUrl);
    const presentNames = new Set<string>();
    for (let i = 0; i < cookies.length; i++) {
      const nameVal = cookies[i].get('name');
      if (typeof nameVal === 'string') {
        presentNames.add(nameVal);
      }
    }
    let allPresent = true;
    for (let i = 0; i < this.cookieNames.length; i++) {
      if (!presentNames.has(this.cookieNames[i])) {
        allPresent = false;
        break;
      }
    }
    if (allPresent) {
      const payload = new Map<string, Object>();
      payload.set('finalUrl', finishedUrl);
      payload.set('cookies', cookies);
      this.finishAndClose(payload);
    }
  }

  onBackPress(): boolean {
    this.finishAndClose(null);
    return true;
  }

  build() {
    Column() {
      Row() {
        Button('取消')
          .type(ButtonType.Normal)
          .backgroundColor(Color.Transparent)
          .fontColor('#E2E8F0')
          .fontSize(15)
          .onClick(() => {
            this.finishAndClose(null);
          })

        Text(this.titleText)
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .fontColor('#F8FAFC')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        Button('完成登录')
          .type(ButtonType.Normal)
          .backgroundColor('#2563EB')
          .fontColor('#FFFFFF')
          .fontSize(14)
          .borderRadius(8)
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .onClick(() => {
            this.completeWithCurrentUrl();
          })
      }
      .width('100%')
      .height(52)
      .padding({ left: 8, right: 12 })
      .backgroundColor('#0F172A')

      Web({
        src: this.targetUrl,
        controller: this.controller,
        incognitoMode: true
      })
        .width('100%')
        .layoutWeight(1)
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .onPageEnd((event) => {
          if (event && event.url) {
            this.currentUrl = event.url;
            this.checkAutoComplete(event.url);
          }
        })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B0F1A')
  }
}
