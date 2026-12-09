# Billow 1.0.0

打开 [Piploft.xcodeproj](Piploft.xcodeproj) 进入原生 iOS 工程。最低系统为 iOS 17，开发工具链使用 Xcode 27.2。工程描述位于 [project.yml](project.yml)，修改目标、依赖或 Scheme 后可用 `xcodegen generate` 重新生成。

## 运行环境

共享 Scheme **billow** 的 Debug、Release 和 Production 均使用生产 Bundle ID 和业务包名 `io.silverquay.billowdrive`。

三套配置共用 [Billow 生产服务参数](Config/Common.xcconfig)。

| 配置项 | 当前值 |
| --- | --- |
| 网盘 API | `https://6o368gc9.billow.uno/app-api/billow` |
| 发行配置 | `name=Billow`、`platform=IOS`，版本取打包版本号 |
| Google iOS 客户端 | `19758702852-fiq75o6mllba67ujtit6ak7fm1ukamav.apps.googleusercontent.com` |
| 广告 | `ca-app-pub-4423220037289714~5109984033`，广告位由发行配置中的 `adList` 提供 |
| 月付 | `billowdrive.plus.monthly`，参考价 USD 9.99，Flow 下单值 999 |
| 年付 | `billowdrive.plus.yearly`，参考价 USD 99.99，Flow 下单值 9999 |
| 网站与协议 | [官网](https://www.billow.uno) · [隐私政策](https://www.billow.uno/privacy-policy/) · [使用条款](https://www.billow.uno/terms-of-service/) |
| 签名与分享 | 自动签名，团队 `JPTS6M4T5B`。分享入口为 `billow://open?link=<短码>`，也支持旧的 `piploft://` 入口 |

Flow 收据环境依据后台订单配置。单独的 `billow Local StoreKit` Scheme 用于 Xcode 本地商品测试。当前「删除账户」为本机演示。确认后清除本机登录凭据，显示退出成功，再返回登录页。云端账号和文件会保留。

换机时，「恢复购买」先查询当前 Billow 账号的云端权益。如果需要补验付款，新设备用 Apple 已验证交易匹配 iCloud 钥匙串中的原业务订单，再向 Flow 提交收据。新购会保存订单关联；已有订单需在旧设备上用原 Billow 账号打开新版，且两台设备启用同一 iCloud 账号的钥匙串同步。仅凭 Apple 交易号无法从现有接口找回遗失的业务订单号。

## 登录与首次使用

首次启动默认使用英语。用户可在 Profile → Language 中切换语言或选择跟随系统，选择会在下次启动时保留。

登录页提供 Apple 和 Google 两种授权方式。阅读并勾选使用条款和隐私政策后即可继续。

Billow 的桌面图标采用 E 款 Nimbus 双云设计。玻璃文件袋里前后叠放着两朵云，袋面带有小写 b。新用户引导沿用登录页的钴蓝玻璃背景。[双云原稿](Design/Billow-Frost-Clouds/E-Nimbus-Twin.png) · [桌面图标](Piploft/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png)

此前的设计稿保留在 Design 目录，记录改名前的布局与视觉。[历史英文界面稿](Design/Piploft-UI-Preview.png) · [历史底栏与空状态稿](Design/Piploft-Icon-and-Empty-States.png)

Apple 每次授权都生成随机值，计算 SHA-256 后把同一个 `nonce` 交给 Apple 并随 `identityToken` 发往 `POST /app-api/billow/auth/apple-login`。Google Sign-In SDK 取得 `idToken` 后调用 `POST /app-api/billow/auth/google-login`。两种请求均带 `source=ios` 和 `packageName=io.silverquay.billowdrive`。登录成功后把 Ecloud 返回的会话存入钥匙串，后续网盘请求通过 `Authorization: Bearer` 使用该会话的 `accessToken`。[登录实现](Piploft/Accounts/Identity.swift)

每次冷启动，客户端独立调用 `POST /app-api/billow/auth/app_tourist_login`，使用持久安装标识和 `source=io.silverquay.billowdrive`，并接收可选的启动短链。网盘使用 Apple 或 Google 登录取得的业务会话。

按后端确认的重复登录约定，首次授权成功后，客户端将 Apple 的 identityToken 和同次 nonce，或 Google 的 idToken，与业务会话一起存入本机钥匙串。后续冷启动使用原登录接口重新换取业务令牌，并核对返回的 userId。遇到暂时性错误可以点「重试」复用已存授权，也可以主动重新授权。断网且本机会话仍有效时，可选择继续使用已存会话。旧版本缺少授权参数时需要再授权一次。退出账号会一并清除保存的授权参数。

新用户先选择免费使用或查看付费方案。账户类型优先取服务端新用户标记，其次参考注册时间。两种信息都缺少时，该账户首次在本机登录会看到一次引导。老用户中的非会员每天首次打开应用会看到订阅提示，按账户和设备本地日期记录。遇到播放、保存或购买时，提示延后显示。从外部分享进入后，完成引导即可继续浏览原分享。

五个主标签页顶部都可以点 **Billow Plus** 进入独立订阅页，页面打开时向 App Store 一次读取月付和年付的当地价格。未取得报价的档位标注参考价或待定，可重新加载。页面提供系统订阅管理和恢复购买入口。点返回会回到原来的页面。从转存提示进入时，会保留文件选择和目标目录。

## 保存与续播

首页展示当前账户的保存和观看历史，可从最近三部尚未看完的视频中选择续播。搜索记录在打开搜索页后显示。从观看历史进入时按文件恢复进度，播完的视频可从头重看。流媒体暂时无法跳到断点时，原进度会保留到播放追上该位置或播完。

分享目录每层首开默认全选，翻页和切换布局会保留手动选择。空间足够时，免费账户可查看订阅或继续保存。全部保存成功后顶部提示约 3 秒自动收起。批量操作分别显示预检和保存进度。全选已加载完的目录且所有子项都是首次转存的文件时，客户端用一次目录预检核对数量和总字节数。选了部分文件、含子文件夹或数量与容量对不上时，改按各自的虚拟短链核对，最多四项并行。核实过的预检结果在本次目录状态未变时最多复用 60 秒，写入前仍刷新权益、用量及目标目录。写入始终使用各个选中节点自己的短链。

写入使用 `POST /app-api/billow/resource/bind/batch`，请求包含短链数组 `externalLinks` 和数字 `parentId`，根目录为 `0`。每批最多 100 项，超过时顺序分批。客户端逐批核对节点数、返回顺序、短链、父目录、文件类型及服务端报告的大小。某批被拒绝时服务端整批回滚，分享页保留失败及尚未发送的勾选，已确认的项目计入保存历史。超时后再次保存会先核对目标目录，已确认的项目从本次待保存列表移除。实现见 [Drive.swift](Piploft/Drive/Drive.swift)。

页面背景延伸到屏幕边缘，滚动内容会为玻璃底栏留出其实际高度。导航、保存目录、播放进度和账户状态独立于容器尺寸。iOS 27.1 及以上读取容器边距、折叠与遮挡区域，较早系统使用常规安全区定位按钮。视频默认按比例铺满屏幕，点 **Fit video** 可以显示完整画面，点 **Fill screen** 可以恢复铺满。

## 空间整理与链接收件箱

底栏中央的 **Organize（整理）** 默认打开 **Storage（空间整理）**。页面显示用量和最大的五个文件，可展开所有已知大小的文件排行。点 **Scan shared folders** 可扫描尚未展开的分享目录。扫描显示进度，取消后仍会重新读取已展开的内容。点 **Same-source copies（同源副本）** 可按分享短码对比各份文件或文件夹的路径。删除需要逐项确认，客户端会再次检查删除范围之外还保留着一份同源副本。

切到 **Link inbox（链接收件箱）**，可以粘贴分享链接或短码并添加备注，也可以在分享页点 **Keep link**。同一短码只收一次。点一条记录的更多按钮可修改或清空备注。清空后显示已获取的分享名称，尚未取得名称时显示短码。收件箱按账户保存在当前设备，打开后可选择文件和目标目录进行批量转存。移出收件箱只移除这条记录。
