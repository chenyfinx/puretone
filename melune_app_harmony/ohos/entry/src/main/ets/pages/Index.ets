
import common from '@ohos.app.ability.common';
import { FlutterPage } from '@ohos/flutter_ohos'
import { webview } from '@kit.ArkWeb';
import { MeluneLxRuntime } from '../plugins/MeluneLxRuntime';
import { MelunePluginRuntime } from '../plugins/MelunePluginRuntime';

let storage = LocalStorage.getShared()
const EVENT_BACK_PRESS = 'EVENT_BACK_PRESS'

@Entry(storage)
@Component
struct Index {
  private context = getContext(this) as common.UIAbilityContext
  @LocalStorageLink('viewId') viewId: string = "";
  /** 洛雪/插件 .js 的隐藏 JS 沙箱：1vp 大小、几乎全透明，只负责跑脚本 */
  private lxController: webview.WebviewController = new webview.WebviewController();
  private lxRuntime: MeluneLxRuntime = MeluneLxRuntime.instance();
  /** 第三方插件（melune-ext/v1）的隐藏 JS 沙箱 */
  private pluginController: webview.WebviewController = new webview.WebviewController();
  private pluginRuntime: MelunePluginRuntime = MelunePluginRuntime.instance();

  build() {
    Stack() {
      Column() {
        FlutterPage({ viewId: this.viewId })
      }

      Web({ src: 'resource://rawfile/lx_host.html', controller: this.lxController })
        .width(1)
        .height(1)
        .opacity(0.01)
        .hitTestBehavior(HitTestMode.None)
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .javaScriptProxy({
          object: this.lxRuntime.proxyObject(),
          name: 'meluneLx',
          methodList: MeluneLxRuntime.getProxyMethods(),
          controller: this.lxController
        })
        .onControllerAttached(() => {
          this.lxRuntime.attachController(this.lxController);
        })
        .onPageEnd(() => {
          this.lxRuntime.onPageReady();
        })

      Web({ src: 'resource://rawfile/plugin_host.html', controller: this.pluginController })
        .width(1)
        .height(1)
        .opacity(0.01)
        .hitTestBehavior(HitTestMode.None)
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .javaScriptProxy({
          object: this.pluginRuntime.proxyObject(),
          name: 'melunePlugin',
          methodList: MelunePluginRuntime.getProxyMethods(),
          controller: this.pluginController
        })
        .onControllerAttached(() => {
          this.pluginRuntime.attachController(this.pluginController);
        })
        .onPageEnd(() => {
          this.pluginRuntime.onPageReady();
        })
    }
    .width('100%')
    .height('100%')
  }

  onBackPress(): boolean {
    this.context.eventHub.emit(EVENT_BACK_PRESS)
    return true
  }
}
