import SwiftUI

/// 使用说明（R10.4、v2 R14）。提到的按钮、标签页、菜单名称都要和界面上的文字一致。
struct GuideView: View {
    @Environment(\.snapshotMode) private var snapshotMode

    private struct Step {
        let symbol: String
        let title: String
        let body: String
    }

    private let steps: [Step] = [
        Step(symbol: "list.bullet.rectangle", title: String(localized: "准备会议与会中提问"),
             body: String(localized: "按「准备会议」填写主要内容、本场目标、角色和已有问题，保存后点「开始这场会议的录音」。开启会中提问助手后，会前资料和实时定稿文字会交给当前整理工具处理，约每 30 秒更新建议；可以点「立即分析」，把问题标成「已问」或「忽略」。录音结束后，在「提问」标签页查看全部问题；会后整理也会参考这些目标和问题。")),
        Step(symbol: "record.circle", title: String(localized: "录音或导入"),
             body: String(localized: "按工具列的「录音」（⌘R）开始录；点按钮旁的箭头可以选录音来源和麦克风，在线会议请选「麦克风＋电脑声音（在线会议）」，对方的声音也会录进来。录音画面的音量条旁写着正在用哪一支麦克风，点一下可以换；蓝牙耳机连着时，系统可能自动改用耳机的麦克风，现场会议记得换成这台 Mac 的麦克风。已经有录音档的话，拖进窗口、按侧栏下面的「导入」（⌘O），或拖到 Dock 上的拾音图标都可以。视频、音档在网络上的话，按「导入」选「从网址导入…」（⇧⌘O）粘贴网址，或把浏览器的网址拖进窗口：只用在你有权使用的内容（自己的、公司内部的、取得授权的），拾音只下载声音再转录，第一次用会先说明、要你同意。")),
        Step(symbol: "text.bubble", title: String(localized: "边录边看、边记"),
             body: String(localized: "录音中画面左边是实时逐字稿，讲完几秒内就会出现；右边「我的笔记」每换一行会自动记下当时的录音时间（录完在逐字稿标签页顶部的「我的笔记」还能改）。重要的地方按「标记重点」（⌘B），在其他 app 里也可以按 ⌃⌥⌘B。需要中断时按「暂停」（⇧⌘P），暂停的时间不会录进去。截屏、翻译、字幕、只暂停麦克风，看下面的「录音中」。")),
        Step(symbol: "waveform", title: String(localized: "正式转录、分辨说话者"),
             body: String(localized: "按「停止并转录」后，拾音会在这台 Mac 上重新转录（中文、英文用 Breeze ASR 25，\(MeetingLanguage.uiNames(model: "turbo"))用 Whisper large-v3-turbo，\(MeetingLanguage.uiNames(model: "qwen"))用 Qwen3-ASR），并分辨不同的说话者。等待的时候，会议记录会先用实时逐字稿整理一份草稿，正式版好了会自动换掉。逐字稿上点「说话者 1」可以改成人名，整场都会跟着改；拾音会记住这个人的声音，之后的会议自动带入名字（标「自动」，认错了点一下就能改）。")),
        Step(symbol: "doc.text", title: String(localized: "看会议记录"),
             body: String(localized: "轉錄完會自動整理。「紀錄」分頁由上而下是摘要、決議、待辦、未決問題和依議題分段的討論；每一條後面的時間點點一下，就從錄音那裡開始播放。上方的「條列｜心智圖」可以把紀錄畫成心智圖，一眼看出有哪些議題。會議標題下方右邊的選單（寫著「一般會議・中文」這類）可以把範本換成一對一、訪談、課堂／演講、腦力激盪等格式，換完從「更多 → 重新處理」選「重新整理會議紀錄」。想找某件事，可以在「提問」分頁直接問，例如「預算最後決定多少？」，回答先給結論，再條列重點，每一點後面的編號點了就從錄音那裡播放；工具列的「提問」可以一次問所有會議，問「上週決定了什麼」也會照日期找。")),
        Step(symbol: "questionmark.bubble", title: String(localized: "回答待确认、修改"),
             body: String(localized: "整理时没把握的人名、专有名词、负责人和期限会列成待确认的题目。记录里有疑问的那一条旁边会有「？」，点了就能当场回答；记录上方右边的「待确认 N」点开可以一次看完。能用是或否回答的直接按「是」「不是」（按「是」不用等整理工具），其他的在「你的回答」字段回答，按「送出」，会议记录就会依你的答案修正；看不懂或不重要的按「略过」，或一次「全部略过」。也可以按铅笔图标直接改。改错了按铅笔旁的「复原上一版」图标。")),
        Step(symbol: "square.and.arrow.up", title: String(localized: "导出、分享"),
             body: String(localized: "按右上角的「导出」（⌘E）：会议记录可以存成 Markdown、PDF、Word，心智图可以存成 PNG、PDF、SVG；逐字稿可以存成 txt、srt、vtt、Word；录音可以存成 m4a、wav；「整场会议（.shiyin）」可以传给同事，对方双击就能导入。「导出」旁边的箭头可以直接复制会议记录或心智图的图片，贴到 Notion、Slack 或邮件。会议标题旁的「分享」按钮：登录公司的服务器时可以传给同事、建立链接（对方在侧栏的「与我分享」导入，或把网址贴到「导入」里的「从网址导入…」）；没有的话用「用 email 寄出…」，拾音做好 PDF、Word 或整场会议的附件，打开你的邮件 app 的新邮件。")),
    ]

    var body: some View {
        if snapshotMode {
            content
        } else {
            ScrollView { content }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 30) {
            VStack(alignment: .leading, spacing: 8) {
                Text("拾音使用说明").font(.songti(30))
                Text("拾音把会议变成逐字稿和会议记录。录音、转录、说话者识别都在这台 Mac 上完成。")
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 22) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        Text("\(index + 1)")
                            .font(.callout.monospacedDigit().weight(.semibold))
                            // 浅色模式白字、深色模式深色字，在青瓷绿上都看得清楚
                            .foregroundStyle(Color(nsColor: .textBackgroundColor))
                            .frame(width: 24, height: 24)
                            .background(Color.celadon, in: Circle())
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                        VStack(alignment: .leading, spacing: 6) {
                            Label(step.title, systemImage: step.symbol)
                                .font(.songti(18))
                                .labelStyle(GuideTitleLabelStyle())
                            Text(step.body)
                                .fixedSize(horizontal: false, vertical: true)
                                .lineSpacing(3)
                        }
                    }
                }
            }

            // 录音中的截屏、翻译、字幕、暂停麦克风（R109、R132、R116）
            GuideSection(title: MeetingLanguage.ui(zh: "录音中", en: "While Recording")) {
                GuideBullet(String(localized: "按「截屏」（⇧⌘S，在其他 app 里按 ⌃⌥⌘S）截下光标所在的屏幕，例如正在分享的演示文稿；画面会夹在逐字稿里，整理时一起参考。也可以把图片拖进录音画面。"))
                GuideBullet(String(localized: "英文、日文、韩文会议时，用实时逐字稿上方的「翻译」菜单翻成中文：翻译在上、原文在上或只看翻译，还没说完的那一句也会先翻。用 macOS 内置的翻译，在这台 Mac 上翻，不会存起来。第一次录外语会议时拾音会问你要不要翻；录音按钮旁箭头的菜单、设置 → 转录的「翻译」也可以开关。"))
                GuideBullet(String(localized: "按录音画面的「字幕」（⌃⌥⌘T）打开浮动的字幕窗口，显示最新几句（或翻译）。全屏幕开 Zoom、Meet 时也看得到，可以拖、拉大小，滑过时可以调字的大小；分享画面时别人看不到。"))
                GuideBullet(String(localized: "录「麦克风＋电脑声音」时，用喇叭开会或在会议软件按了静音，按麦克风图标、⇧⌘M 或在其他 app 里按 ⌃⌥⌘M，只暂停拾音的麦克风，电脑声音照录；暂停中菜单列是斜线的麦克风，逐字稿会标出暂停的时段。"))
            }

            GuideSection(title: String(localized: "找会议、播放")) {
                GuideBullet(String(localized: "侧栏上方的「搜索所有会议」会同时搜标题、逐字稿、会议记录和你的笔记，点结果就跳到那一段。"))
                GuideBullet(String(localized: "点任何时间点或窗口底部的时间轴就从那里播放，空白键播放或暂停；播放列右边可以选 0.75×～2× 的速度。"))
                GuideBullet(String(localized: "逐字稿里琥珀色的段落识别信心比较低，值得回头听；时间轴上的三角形是待确认题目、圆点是你标的重点；时间轴上面的色块是议题，点了从那个议题开始听。"))
                GuideBullet(String(localized: "会议可以分文件夹：在会议上按右键（或「更多」）选「移到文件夹」→「新文件夹…」。侧栏的文件夹点一下就在原地展开最近 5 场，下面的「其他会议」只列不在文件夹里的会议。展开后点「显示全部」，下面的列表就只看这个文件夹，这时新录的和导入的会议都会放进去（共用文件夹除外，要自己移进去）。文件夹按右键可以重命名或删除（会议会保留）。"))
                GuideBullet(String(localized: "会议多了可以整理：列表上方那一行右边的「显示方式」（菜单列的「显示方式」也有）可以照日期、标题、长度排序，依月份或文件夹分组，只看有待确认、有你的待办、某个人参加或某个模板的会议。文件夹按右键选「自动加入的条件…」，例如标题有「周会」、某几个人都参加，新的会议整理完就自动放进去。"))
                GuideBullet(String(localized: "侧栏太长时可以收起来：点「文件夹」「其他会议」这些标题就收起或展开；展开的会议点一下直接打开。"))
                GuideBullet(String(localized: "每一种东西都可以直接改：侧栏的会议、文件夹、人物按右键，或鼠标移上去时右边的「⋯」；选到时按 Return 重命名、按 Delete 删除。会议记录的每一条双击就能改，按右键可以删掉那一条（改错了用「会议 → 复原上一版会议记录」）。会议页上方的说话者点名字就能重命名。"))
                GuideBullet(String(localized: "删除的会议会先放进侧栏最下面的「垃圾桶」，30 天内都可以还原。"))
                GuideBullet(String(localized: "说话者分得太少（人多、吵杂、手机放在桌上远距收音）时，从「更多 → 重新处理」选「重新识别说话者…」，告诉拾音大约几个人。只会重新分辨谁在说话，逐字稿的文字不会变。录音中（会议标题下方右边的菜单里的「大约几个人」）或导入时也可以先选。"))
                GuideBullet(String(localized: "说话者分错了：同一个人被分成两位，点说话者的名字选「合并到…」；某几句分错人，在逐字稿按右键选「这句是谁说的」。改错了，点说话者的名字或按右键选「复原」。"))
                // 人物页（design §60、R85）
                GuideBullet(String(localized: "侧栏上方切到「人物」，可以看拾音认识的每个人：一起开过哪些会议、每场说了多久、负责哪些待办（点了就打开那场会议、从那里播放）。人物页的名字下面可以重命名、把被记成两个名字的同一个人合并，或移除这个人；侧栏的人按右键或滑过时右边的「⋯」也一样。"))
                // 我的声音（design §56、R80.6）
                GuideBullet(String(localized: "到「设置 → 说话者 → 我的声音」录一段自己的声音（照着画面上的文字念约 20 秒），第一场会议就认得你：声音像你的说话者会直接带入你的名字，没把握时在待确认问你。录音只用来算声音特征，算完就删掉。"))
                // 声纹不被带歪（design §104、R130）
                GuideBullet(String(localized: "帮说话者取名时，「用这段声音认得他」默认是勾的，之后的会议会自动认出他；这位说话者其实混了别人、或收音很差时取消勾选，名字照改、但不记这段声音。人物页的「会议」里，拿来认他的那几场后面有声音图标，按右键（或「⋯」）可以「不要用这场的声音认他」或改回来。"))
                // 待办加进提醒事项（design §52、R76.8）
                GuideBullet(String(localized: "待办可以加到 macOS 的「提醒事项」：在记录的「待办」右边按「加到提醒事项」，会加进「拾音」列表；期限是日期的会设成到期日，点提醒里的链接就回到这场会议的那个时间点。加过的不会重复加，在提醒事项里完成的，记录里那一条会打勾。"))
                // 录音岛（design §57、R81.10）
                GuideBullet(String(localized: "录音中屏幕上方正中间会出现录音岛（有浏海的 Mac 接在浏海两侧），显示录了多久、音量和收音提醒；鼠标移上去可以暂停、标记重点、停止并转录，不用切回拾音。全屏幕开会、换桌面都看得到，分享画面时对方看不到。不想要的话到「设置 → 录音」关掉「在屏幕上方显示录音岛」。"))
                GuideBullet(String(localized: "开 Zoom、Teams、Google Meet 等在线会议时，拾音会提醒你开始录音（打开录音岛时提醒出现在岛上）；会议好像结束时提醒停止。不想被某个 app 提醒，在提醒上按「不要再提醒」。"))
                // 定时停止（design §84、R110）
                GuideBullet(String(localized: "录一场不会一直守着的在线分享、讲座时，按录音画面计时旁边的「定时停止」，选 1 小时后、2 小时后或「指定时间…」（例如 16:00），时间到拾音会自己停止并转录，暂停也照算。菜单列的拾音图标、「文件」菜单也可以设置或取消。"))
                // 导出的进度（design §94、R120）
                GuideBullet(String(localized: "导出录音、整场会议封包时看得到完成的百分比，可以中途取消。"))
                GuideBullet(String(localized: "遇到问题，可以从「辅助说明」菜单选「反馈问题…」，会附上版本和环境（不含会议内容）。"))
            }

            // 会议的参考文档（design §39.6、R61.10）
            GuideSection(title: String(localized: "会议的参考文档")) {
                GuideBullet(String(localized: "会议中一起讨论的文档（演示文稿、规格书、报价单、白板照片）可以加进会议：会议标题下回纹针图标的菜单（还没有文档时写「加入文档」）选「加入文档…」，或把 PDF、Word、PowerPoint、图片拖进窗口。纯文字、Markdown 要从「加入文档…」选（拖进来的 txt 会当成逐字稿、md 会当成笔记）。"))
                GuideBullet(String(localized: "整理会议记录、提问时，文档读出来的文字会一起送给整理工具，帮忙看懂讨论、写对数字和名称。记录还是以会议中讲的为准，用到文档的地方会注明出处，会议说的跟文档不一样时会列成待确认。已经整理好的会议加了文档，按记录上方的「刷新会议记录」。"))
                GuideBullet(String(localized: "扫描的 PDF、图片用 macOS 的文字识别读出文字。一场会议的文档合计最多 4 万字，太长的只送前面的部分。Keynote、Pages 请先导出成 PDF。"))
            }

            // 让 AI 工具读取会议（本地 MCP，design §44.4、R69）
            GuideSection(title: String(localized: "让 AI 工具读取会议")) {
                GuideBullet(String(localized: "Claude Code、Claude Desktop、Codex 等支持 MCP 的 AI 工具可以直接读拾音的会议：到「设置 → AI 工具」打开「让 AI 工具读取会议」，再按「加到 Claude Code」「加到 Codex」或「加到 Claude Desktop」。其他工具用「复制」自己粘贴设置。拾音不用开着。"))
                GuideBullet(String(localized: "加好之后在 AI 工具里直接问，例如「列出我这周的会议」「上周所有会议的待办有哪些」「找出提到预算的会议，整理成一段给主管」，也可以跟其他工具一起用（把待办开成工单、写周报）。回答里的会议链接点了会打开拾音、跳到那个时间点。"))
                // 修改、删除（design §133.5、R158）
                GuideBullet(String(localized: "默认只能读。在「AI 工具可以做的事」选「可以修改」，AI 工具也能帮你改会议记录（例如回答待确认）、标题、日期、参与者、文件夹、说话者的名字，或取代听错的字；选「可以修改和删除」还能把会议移到垃圾桶（30 天内可以还原）。改过的会议记录可以从版本记录复原；正在录音、转录或整理的会议不能改。"))
                GuideBullet(String(localized: "垃圾桶里的会议、正在录的会议读不到。读到的会议内容会交给那个 AI 工具处理，跟整理会议记录一样会离开这台 Mac；关掉开关就读不到了。"))
            }

            GuideSection(title: String(localized: "设置（⌘,）")) {
                GuideBullet(String(localized: "「整理工具」：选 Claude、Codex、Antigravity（需要先安装并登录对应的 CLI），或填 Anthropic、OpenAI 的 API key。觉得整理太慢，可以在「模型」填比较快的模型，例如 sonnet。「模板」那一页内置五种；也可以复制一份来改，或自己添加段落与指示。"))
                GuideBullet(String(localized: "「录音」「转录」：录音来源和麦克风、在线会议的提醒和快捷键；会议语言、正式转录的引擎、要不要实时逐字稿和说话者识别（转录模型在「模型与空间」下载）。「正式转录」可以选 Breeze ASR 25（建议，联发科的台湾模型，会参考词汇表）、Qwen3-ASR（阿里巴巴开源，多人会议漏字少，全程本机）或 macOS 内置（不用下载模型、速度快，但英文专有名词比较容易错）。「说话者识别的模型」可以选 Nemotron-3（实验性，英文会议分得比较准，最多分 8 人）。录「麦克风＋电脑声音」时，「转录前消除喇叭的回音」会先扣掉麦克风录到的对方声音。"))
                GuideBullet(String(localized: "「说话者」：拾音认识的人和他们的声纹，可以改名、删除，或关掉记住声音的功能。"))
                // 词汇表放在侧栏（design §103、R129.3）
                GuideBullet(String(localized: "词汇表在主窗口侧栏的「词汇」：加入系统名、产品名、人名的正确写法，这对专有名词的正确率影响很大。在上面的框打字就能找，没有的词按 Return 加入（可以一次粘贴好几个）；点一下选、⌘ 或 ⇧ 点击好几个一起加到群组或删除，双击直接改；导入导出在右上角的「⋯」。转录时会先放跟这场会议有关的词。设置的「词汇表」页有「打开词汇表」。"))
                GuideBullet(String(localized: "「检查与更新」：检查更新（有新版时拾音会询问，同意后自动下载、验证并重新打开；也可以从「拾音」菜单选「检查更新…」）、环境检查；录音和模型占用的空间在「模型与空间」。"))
                // 分享画面时藏起拾音的窗口（design §53、R77.2）
                GuideBullet(String(localized: "「一般」的「分享画面时藏起拾音的窗口」：打开后，用 Zoom、Teams、Google Meet 分享整个屏幕时别人看不到拾音，截屏、屏幕录像也拍不到。"))
                // 只在菜单列（design §113、R141）
                GuideBullet(String(localized: "「一般」的「在 Dock 显示拾音」：关掉后，没有开着拾音的窗口时 Dock 上不会有拾音，只留菜单列的图标；打开主窗口或设置时才暂时出现。"))
                if EnterpriseServer.shared.hasAccount && !EnterpriseServer.shared.transcribes {
                    // 公司关掉服务器转录（R50.9）：账号页没有转录的选项
                    GuideBullet(String(localized: "「账号」：登录的公司服务器、你的账号，可以选要不要用它整理，或退出登录。公司的服务器没有提供转录，录音在这台 Mac 上转录。整理工具选「公司」就用公司的模型。"))
                } else if EnterpriseServer.shared.hasAccount {
                    GuideBullet(String(localized: "「账号」：登录的拾音云端或公司的服务器、你的账号，可以选要不要用它转录、整理，或退出登录。整理工具选「公司」或「拾音云端」就用那边的模型。"))
                } else if !CloudService.isAvailable {
                    // 云端还没开放（R136.8）：账号只能登录公司的服务器
                    GuideBullet(String(localized: "「账号」：输入公司给的网址，登录公司架好的拾音服务器，就能用公司的服务器转录、整理、分享会议（拾音云端即将推出）。不登录也能用所有本机的功能。"))
                }
            }

            GuideSection(title: String(localized: "资料与隐私")) {
                GuideBullet(String(localized: "录音、逐字稿和会议记录都只存在这台 Mac 上（~/Library/Application Support/Shiyin），不会被 iCloud 同步。"))
                GuideBullet(String(localized: "实时逐字稿、正式转录、说话者识别都在本机进行，不需要网络。翻译用 macOS 内置的翻译，也在这台 Mac 上。"))
                GuideBullet(String(localized: "整理、回答待确认、提问、猜说话者时，会把逐字稿文字、你的笔记、加入的文件读出来的文字和词汇表送到你选的整理工具，录音档和文件的源文件不会送出。选「不整理」就完全离线。"))
                GuideBullet(String(localized: "声纹（说话者的声音特征，一组数字，不是录音）只存在这台 Mac，不会放进导出的 .shiyin 封包。"))
                GuideBullet(String(localized: "API key 存在 macOS 钥匙串，不会写进任何文件。"))
                // 企业服务器（R52.1）：登录了才写，没登录的人照原本的说明
                if EnterpriseServer.shared.kind == .cloud {
                    GuideBullet(String(localized: "登录拾音云端时：选「用拾音云端转录」才会把录音上传到拾音云端转录，转完就删；选拾音云端整理时，逐字稿送到拾音云端整理。说话者在这台 Mac 识别，声纹不会上传。账号、用量（分钟、次数，不含会议内容）存在拾音云端。"))
                } else if EnterpriseServer.shared.hasAccount && !EnterpriseServer.shared.transcribes {
                    // 公司关掉服务器转录（R50.9）：录音不会上传
                    GuideBullet(String(localized: "登录公司的企业服务器时：公司的服务器没有提供转录，录音在这台 Mac 上转录，不会上传；选「公司」整理时，逐字稿送到公司的服务器，由公司选的模型整理（公司机房里的模型，或公司接的 AI 服务）。说话者在这台 Mac 识别，声纹不会上传。公司的后台只看得到用量的数字（几分钟、几次），看不到会议内容。你分享的会议存在公司的服务器，直到你停止分享或到期。"))
                } else if EnterpriseServer.shared.hasAccount {
                    GuideBullet(String(localized: "登录公司的企业服务器时：录音会上传到公司自己的服务器转录，不经过其他云端服务，转完就删；选「公司」整理时，逐字稿送到公司的服务器，由公司选的模型整理（公司机房里的模型，或公司接的 AI 服务）。说话者在这台 Mac 识别，声纹不会上传。公司的后台只看得到用量的数字（几分钟、几次），看不到会议内容。你分享的会议存在公司的服务器，直到你停止分享或到期。"))
                }
                // 匿名使用统计（design §30.5）：有统计网址的版本才写
                if UsageStats.isOffered {
                    GuideBullet(String(localized: "每天送一份匿名的使用统计（版本、系统、录音和转录的分钟数、用了哪些功能、失败的次数和种类），不含任何会议内容。在设置 → 一般可以关掉。"))
                }
            }

            GuideSection(title: String(localized: "系统需求")) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 9) {
                    requirement(String(localized: "芯片"), String(localized: "Apple Silicon（M1 以上）"))
                    requirement(String(localized: "系统"), String(localized: "macOS 26 以上"))
                    requirement(String(localized: "内存"), String(localized: "8 GB 以上。转录加说话者识别时最高约 2.9 GB，长录音分段转录，会议长短影响不大（4 小时的会议 2.9 GB，M3 Pro 实测）"))
                    requirement(String(localized: "磁盘空间"), String(localized: "约 1.7 GB 给模型（转录 1.66 GB、说话者识别 21 MB；开\(MeetingLanguage.uiNames(model: "turbo"))会议另外 574 MB、自动检测语言 60 MB），另外加上录音：转录完会压缩成 m4a，每小时约 10～30 MB"))
                    requirement(String(localized: "先安装"), String(localized: "不需要另外安装任何工具。要整理会议记录的话，安装并登录 claude、codex 或 agy，或准备 Anthropic、OpenAI 的 API key"))
                    requirement(String(localized: "网络"), String(localized: "第一次使用下载模型时需要（约 1.7 GB）；整理会议记录时需要。录音、转录不需要"))
                }
            }

            GuideSection(title: String(localized: "快捷键")) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 7) {
                    shortcut("⌘R", String(localized: "开始或停止录音"))
                    shortcut("⌃⌥⌘R", String(localized: "在其他 app 里也能开始或停止录音（可以在设置 → 录音关掉）"))
                    shortcut("⇧⌘P", String(localized: "暂停或继续录音"))
                    shortcut("⌘B", String(localized: "录音中标记重点"))
                    shortcut("⌃⌥⌘B", String(localized: "录音中在其他 app 里也能标记重点"))
                    shortcut("⇧⌘S / ⌃⌥⌘S", String(localized: "录音中截屏（⌃⌥⌘S 在其他 app 里也能按）"))
                    shortcut("⇧⌘M / ⌃⌥⌘M", String(localized: "录音中暂停或继续录麦克风（⌃⌥⌘M 在其他 app 里也能按）"))
                    shortcut("⌃⌥⌘T", String(localized: "录音中打开或收起字幕窗口"))
                    shortcut("⌘O", String(localized: "导入"))
                    shortcut("⇧⌘O", String(localized: "从网址导入"))
                    shortcut("⌘E", String(localized: "导出"))
                    shortcut(String(localized: "空白键"), String(localized: "播放或暂停"))
                    shortcut(String(localized: "⌘1～⌘3"), String(localized: "切换记录、逐字稿、提问"))
                    shortcut("⌘+ / ⌘−", String(localized: "放大、缩小会议内容的文字（⌘0 回到标准大小）"))
                    shortcut("⌘F", String(localized: "搜索逐字稿（在「逐字稿」）"))
                    shortcut("⌘G / ⇧⌘G", String(localized: "搜索逐字稿时跳到下一个、上一个（也可以按 Return、⇧Return）"))
                    shortcut("⌘,", String(localized: "设置"))
                    shortcut("⌘?", String(localized: "打开这份说明"))
                }
            }

            Text("之后随时可以从「辅助说明」菜单（⌘?）或菜单列的拾音图标，再打开这份说明。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(36)
        .frame(maxWidth: 680, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    private func requirement(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func shortcut(_ keys: String, _ action: String) -> some View {
        GridRow {
            Text(keys).monospaced().foregroundStyle(.primary)
            Text(action)
        }
    }
}

private struct GuideTitleLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon.foregroundStyle(.secondary).font(.body)
            configuration.title
        }
    }
}

private struct GuideSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.songti(18))
            content
        }
    }
}

private struct GuideBullet: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•").foregroundStyle(.secondary)
            Text(text).fixedSize(horizontal: false, vertical: true).lineSpacing(3)
        }
    }
}
