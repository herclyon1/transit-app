# Chizu 地图 App

用苹果原生 SwiftUI + MapKit 做的通勤地图 App，一套代码同时出 Mac 和 iPhone 两个版本，地图默认用苹果地图的 Explore 样式，右上角按钮可切换 Explore / Driving / Transit / Satellite（缩到最远是 3D 地球）。

点地图任意一点：按窗口顶部选的「步行 / 骑车」，从这个点画出 5 分钟一圈的覆盖面（步行到 15 分钟，绿色；骑车到 25 分钟，蓝色），离点越近颜色越深。范围由 FOSSGIS 的公共 Valhalla 路线服务（valhalla1.openstreetmap.de，开源地图数据）实时算，所以要联网；连不上时窗口底部会用中文说明。「公共交通」还没接上，先灰着。

怎么运行：在 Mac 上双击 `Chizu.xcodeproj` 用 Xcode 打开，窗口顶部的运行目标选「My Mac」或某台 iPhone 模拟器，按 ⌘R 运行。不需要付费开发者账号。

说明：Mac 版第零步没开 App Sandbox（只在本机运行），以后要打包发给别人时再开，并加上「允许联网」权限，否则地图出不来。
