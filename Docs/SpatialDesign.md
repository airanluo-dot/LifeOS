# 从世界树到平面文件系统

2026-12-26，设计研究与实现取舍。世界树在 LifeOS 中是一张可缩放的二维目录图。神话、文学、电影和游戏提供的是理解结构的线索，所有形状由资料库数据与本地绘图代码生成。

## 参考资料

| 传统或作品 | 原资料里的线索 | LifeOS 如何取舍 |
| --- | --- | --- |
| [《淮南子·墬形训》](https://ctext.org/huainanzi/di-xing-xun) | 建木立于都广，连接上下，具有中心方位的作用。 | 整库有稳定的根。缩放、进入分支后仍能回到整库。 |
| [北欧诗歌及散文《埃达》中的 Yggdrasill](https://www.worldtreeproject.org/exhibits/show/yggdrasill/the-world-tree-in-literature) 与 [Britannica](https://kids.britannica.com/students/article/Yggdrasil/314289) | 不同根脉、枝冠连接多个区域。沿树的上下方向具有意义。 | 每条连接都是从唯一的父级到一个直接成员。知识关系图另有入口，可以双向追索、成环。 |
| [帕伦克十字神殿世界树研究](https://scholarsarchive.byu.edu/jbms/vol6/iss1/2/) | 树干标示中心，枝端有花，图像可在二维平面上阅读。 | 根、文件夹、文件采用不同端点形态，颜色之外也能凭位置、图标和名称判断。 |
| [托尔金基金会《Tolkien’s Art》](https://www.tolkienestate.com/writing/christina-scull-wayne-g-hammond-tolkiens-art/) 与 [《Leaf, by Niggle》](https://www.tolkienestate.com/writing/priscilla-tolkien-leaf-by-niggle/) | 一棵树可有不同形态的花叶，单片叶子的细节与整株形态相互依存。 | 同一棵树可以容纳资料类型各异的叶节点。局部放大不改变对象身份。 |
| [《阿凡达》制作方资料](https://www.avatar.com/pandorapedia/the-tree-of-souls) | 树冠有垂落的细枝，根系向外辐射，连接通过具体触点建立。 | 被选中节点的路径沿枝条回到来源，命中位置和绘制坐标共用同一套变换。 |
| [《珍爱泉源》美术采访](https://variety.com/2007/film/awards/design-spotlight-the-fountain-1117956944/) | 制作团队强调真实树枝末端与整体自然结构的连贯性。 | 用相切的曲线与渐细轮廓画出枝干。文件夹展开后才出现真实下级。 |
| [任天堂《异度神剑 2》制作人介绍](https://www.nintendo.com/en-gb/News/2017/December/An-introduction-to-Xenoblade-Chronicles-2-from-director-Tetsuya-Takahashi-1314702.html) | 世界树为不同地带提供共同的方向参照。 | 聚焦后根位置换成当前文件夹，单独提供回整棵树的操作。 |
| [暴雪《魔兽世界》翡翠梦境介绍](https://news.blizzard.com/en-us/article/24017025/zone-overview-enter-the-emerald-dream) 与[贝拉梅斯](https://worldofwarcraft.blizzard.com/en-us/news/24050148/seeds-of-renewal-zone-overview-discover-belameth) | 世界树可从种子生长，并成为其他活动发生的空间。 | 每个文件夹可作为新的局部工作起点。可在该处继续导入、分组和移动文件。 |
| [《艾尔登法环》创意总监访谈](https://www.gamesradar.com/elden-ring-fromsoftware-hidetaka-miyazaki-interview/) | 访谈讨论了树在远处的辨识度和视觉引导。 | 用统一主干、分支色和清晰端点形成概览。没有使用作品中的角色、美术素材或场景。 |

这些是针对本次设计的代表性案例，不是对所有文化或作品的穷举。用户要求的最终表现形式是平面 2D。界面不设三维镜头、透视或需要绕行的隐藏背面。

## 两张图表达的含义

- **世界树**回答“材料放在哪里”。一个资料库根、可聚焦的真实文件夹、一条对应一个直接子项的枝。目录移动以稳定对象身份为依据，链接仍固定到原版本。收起与聚焦只改变本机窗口状态。
- **超级时间线**回答“什么时候发生或记录”。纵坐标由真实时间决定。为防同日、同秒甚至同毫秒的资料重叠，卡片能偏离时间锚点，用曲线连接。拥挤时侧向展开，疏开后折回。改变顺序同时翻转锚点和阅读顺序。几何算法、数值边界和实测见[超级时间线引擎](ChronologyEngine.md)。

## Mac 交互

参考 Apple [Gestures](https://developer.apple.com/design/human-interface-guidelines/gestures)、[Pointing devices](https://developer.apple.com/design/human-interface-guidelines/pointing-devices)、[Handling AppKit gestures](https://developer.apple.com/documentation/appkit/handling-appkit-gestures)、[精确滚动增量](https://developer.apple.com/documentation/appkit/nsevent/hasprecisescrollingdeltas)与[工具栏](https://developer.apple.com/design/human-interface-guidelines/toolbars)。

SwiftUI 负责窗口、原生列表、菜单、检查器与缩放控件。AppKit 的原生视图负责精确指针位置、滚轮、捏合、拖拽与响应链。Quartz 每次根据当前比例重绘几何、字体和系统符号，不保存放大的屏幕截图。曲线、卡片和时间刻度按视口裁剪。可访问的列表和定位器提供等价的导航路径。标题检索可以取消，耗时布局在后台生成。真实缩放并不创造原件中不存在的时间精度。

## 数据与验证

[资料夹与导入](Folders.md)定义稳定身份、跨窗口命令、恢复和冲突规则。世界树不会更改跨视图收集的片段。图上操作对象为整件当前资料；通过已收集的固定片段或旧链接返回时，在阅读器中核验原版本。进入目录不扩大 Agent 权限。真实文件夹移动、排序、回收和导入不会重写源磁盘上的原件。
