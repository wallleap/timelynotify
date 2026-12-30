/** 手表端内置的默认服务器配置；不向手表界面开放服务器管理。 */
export class WatchApiConfig {
  /** 首次安装后自动注册使用的默认服务器地址。 */
  static readonly DEFAULT_BASE_URL: string = 'https://timelynotify.oicode.cn';
  /** 服务端设备注册接口路径。 */
  static readonly REGISTER_PATH: string = '/register';
  /** 服务端区分华为手表 Push Token 的平台标识。 */
  static readonly PLATFORM_WEARABLE: string = 'wearable';
  /** 默认服务器在手表首页及详情中使用的固定来源名称。 */
  static readonly DEFAULT_SOURCE_NAME: string = 'TimelyNotify';
}
