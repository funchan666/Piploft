# Billow 1.2.0

打开 [Piploft.xcodeproj](Piploft.xcodeproj) 进入原生 iOS 工程。最低系统为 iOS 17，开发工具链使用 Xcode 27.2。工程描述位于 [project.yml](project.yml)，修改目标、依赖或 Scheme 后可用 `xcodegen generate` 重新生成。

## 测试环境

在 Xcode 中选择共享 Scheme **Billow Testing** 即可使用 Ecloud 测试环境。运行使用 Debug，归档使用 Release，两者都读取 [Testing.xcconfig](Config/Testing.xcconfig)。Google、X 和邮箱的测试参数可在本机的 `Config/Testing.local.xcconfig` 补充。

| 配置项 | 当前值 |
| --- | --- |
| 应用显示名 | `Billow` |
| Ecloud 测试发行配置请求名 | `Billow`，取自应用名称 `$(PRODUCT_NAME)` |
| 服务主机及网盘前缀 | `devapi.io-jp.com`、`/app-api/ecloud` |
| Bundle ID 及业务 packageName | `im.seex.lobo`，沿用 Folmi 1.1.0 的共享测试身份 |
| Apple 测试签名 | 自动签名，团队 `JPTS6M4T5B`，客户端已启用 Sign in with Apple |
| App 分享入口 | `billow://open?link=<短码>`。已发出的 `piploft://open?link=<短码>` 仍可打开，也可粘贴到搜索页或链接收件箱。Universal Links 需要本包关联域名 |
| 测试月付档 | `coins_1.99`，本地参考价 USD 9.99，Flow 下单参数 `usdPrice=999` |
| 测试年付档 | `conis_4.99`，本地参考价 USD 99.99，Flow 下单参数 `usdPrice=9999` |
| 广告 | Google iOS 示例 App ID `ca-app-pub-3940256099942544~1458002511` 及开屏、插页、激励测试广告位 |
| 服务条款、隐私政策、官网、注销接口 | 本包地址待提供，配置项在 [Common.xcconfig](Config/Common.xcconfig) |

原有 `Piploft` Scheme 也连接同一测试服，应用产物为 `Billow.app`。测试配置向 Flow 上报新购和恢复购买时使用 `sandBoxTest: true`。Apple 沙盒购买联调需要 App Store Connect 和 Flow 测试后台登记相同商品。`Piploft Local StoreKit` 另配有 [Xcode 本地订阅目录](Config/Piploft.storekit)。本地参考价和 Flow 下单金额分别配置，客户端在后台核实权益后开通会员。

客户端向测试服请求 `release-package/getV2` 时发送 `name=Billow`、`platform=IOS` 和当前版本 `1.2.0`。测试后台按同名 `Billow` 配置发行记录。

## 登录与首次使用

首次启动默认使用英语。用户可在 Profile → Language 中切换语言或选择跟随系统，选择会在下次启动时保留。

登录和邮箱页使用同一张全屏钴蓝玻璃背景。Apple、Google、X 和邮箱使用等宽等高的按钮和统一的文字起点，默认显示英语。Apple 按钮会打开系统授权面板。邮箱、搜索、链接收件箱和命名弹窗均可轻点空白处收起键盘并保留草稿。[Apple 登录按钮资源](https://developer.apple.com/documentation/signinwithapple/incorporating-sign-in-with-apple-into-other-platforms) · [X 品牌素材](https://about.x.com/en/who-we-are/brand-toolkit)

Billow 的桌面图标采用 E 款 Nimbus 双云设计。玻璃文件袋里前后叠放着两朵云，袋面带有小写 b。启动页和新用户引导使用同一原稿的缩图。[双云原稿](Design/Billow-Frost-Clouds/E-Nimbus-Twin.png) · [桌面图标](Piploft/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png)

此前的设计稿保留在 Design 目录，记录改名前的布局与视觉。[历史英文界面稿](Design/Piploft-UI-Preview.png) · [历史底栏与空状态稿](Design/Piploft-Icon-and-Empty-States.png)

Google Sign-In SDK 取得 `idToken` 后，客户端调用 `POST /app-api/ecloud/auth/google-login`。Apple 系统授权返回 `identityToken` 后，客户端调用 `POST /app-api/ecloud/auth/apple-login`，随请求发送本次交给 Apple 的同一个一次性 `nonce`，并用当前 App 的 Bundle ID 填写 `packageName`。两种方式都使用 `ios` 渠道。成功后将 Ecloud 返回的会话存入钥匙串，后续网盘请求使用该会话的 `accessToken`。实现见 [Identity.swift](Piploft/Accounts/Identity.swift)。

测试 Google 登录时，在本机的 `Config/Testing.local.xcconfig` 填写为 `im.seex.lobo` 签发的 `PIP_GOOGLE_IOS` 及反向回调 Scheme `PIP_GOOGLE_CALLBACK`。若服务端按 Web Client ID 验证受众，同时填写 `PIP_GOOGLE_WEB`。Apple 真机登录需要测试团队为 `im.seex.lobo` 开通 Sign in with Apple，Ecloud 测试服也需接受这个受众。登录文档中的示例包名是 `com.smartplay.iaptest.dev`。

X 使用授权码和 PKCE，回调地址为 `piploft://oauth/x`。X 的测试 Client ID、业务换票路径及邮箱发码、验证码登录和注册路径待确认。客户端已准备好对应表单、回调及业务会话处理。具体请求字段在 [Identity.swift](Piploft/Accounts/Identity.swift)，以收到的服务端契约为准。邮箱流程依赖实际收件验证，所有方式均须取得业务 Token 才能进入网盘。

新用户先选择免费使用或查看付费方案。账户类型优先取服务端新用户标记，其次参考注册时间。两种信息都缺少时，该账户首次在本机登录会看到一次引导。老用户中的非会员每天首次打开应用会看到订阅提示，按账户和设备本地日期记录。遇到播放、保存或购买时，提示延后显示。从外部分享进入后，完成引导即可继续浏览原分享。

## 保存与续播

首页展示当前账户的保存和观看历史，优先推荐最近一部尚未看完的视频。搜索记录在打开搜索页后显示。从观看历史进入时按文件恢复进度，播完的视频可从头重看。流媒体暂时无法跳到断点时，原进度会保留到播放追上该位置或播完。

分享目录每层首开默认全选，翻页和切换布局会保留手动选择。免费账户即使空间足够也会看到订阅选项，并可继续免费保存。批量操作分别显示预检和保存进度。全选已加载完的目录且所有子项都是首次转存的文件时，客户端用一次目录预检核对数量和总字节数。选了部分文件、含子文件夹或数量与容量对不上时，改按各自的虚拟短链核对，最多四项并行。核实过的预检结果在本次目录状态未变时最多复用 60 秒，写入前仍刷新权益、用量及目标目录。写入始终使用各个选中节点自己的短链。

写入使用 `POST /app-api/ecloud/resource/bind/batch`，请求包含短链数组 `externalLinks` 和数字 `parentId`，根目录为 `0`。每批最多 100 项，超过时顺序分批。客户端逐批核对节点数、返回顺序、短链、父目录、文件类型及服务端报告的大小。某批被拒绝时服务端整批回滚，分享页保留失败及尚未发送的勾选，已确认的项目计入保存历史。超时后再次保存会先核对目标目录，已确认的项目从本次待保存列表移除。实现见 [Drive.swift](Piploft/Drive/Drive.swift)。

页面使用 SwiftUI，系统授权、购买、文件选择与播放分别使用原生框架。导航、保存目录、播放进度和账户状态独立于容器尺寸。iOS 27.1 及以上读取容器边距、折叠与遮挡区域，较早系统使用常规安全区。

## 空间整理与链接收件箱

底栏中央的 **Organize（整理）** 默认打开 **Storage（空间整理）**。页面显示用量和最大的五个文件，可展开所有已知大小的文件排行。点 **Scan shared folders** 可扫描尚未展开的分享目录。扫描显示进度，取消后仍会重新读取已展开的内容。点 **Same-source copies（同源副本）** 可按分享短码对比各份文件或文件夹的路径。删除需要逐项确认，客户端会再次检查删除范围之外还保留着一份同源副本。

切到 **Link inbox（链接收件箱）**，可以粘贴分享链接或短码并添加备注，也可以在分享页点 **Keep link**。同一短码只收一次。点一条记录的更多按钮可修改或清空备注。清空后显示已获取的分享名称，尚未取得名称时显示短码。收件箱按账户保存在当前设备，打开后可选择文件和目标目录进行批量转存。移出收件箱只移除这条记录。
