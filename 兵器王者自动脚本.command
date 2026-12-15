#!/usr/bin/swift
// 微信小游戏 · 兵器王者  |  macOS 14+  |  只用 macOS 自带框架
// 双击打开控制面板。检测为只读，执行一轮或循环会实际消耗游戏资源。
// --image 文件名 为本地截图检查，--self-test 为离线测试，均不会点击。
// 只认右侧 9:16 游戏画面，画面坐标按 828 × 1472 归一化。
// 保持自动打磨、自动鉴定开启。按锻造页底部总价和倍数核对后点击。
import Foundation
import AppKit
import ImageIO
import CoreGraphics
import ScreenCaptureKit
import Vision
import Darwin

enum Rule {
    static let poll: Double = 12
    static let names = ["武器攻击", "武器生命"]
}
// 按实际矿石预算规划。已在本机核对 ×10 的单次总价为 5000。
struct Budget:Equatable {
    static let unit=500
    static let standard=Budget(5000)!
    static let maxOre=99500
    let ore:Int
    init?(_ n:Int) {
        guard (Self.unit...Self.maxOre).contains(n),n%Self.unit==0 else{return nil}
        ore=n
    }
    var weapons:Int { ore / Self.unit }
    var order:[Int] {
        var result=Array(repeating:10,count:weapons/10)
        if weapons%10>0 {result.append(weapons%10)}
        return result
    }
    var batches:String {
        if weapons==1 {return "单次打造 1 把"}
        if weapons<=10 {return "一次批量打造 \(weapons) 把"}
        let rest=weapons%10
        return "\(weapons/10) 批 × 10 把"+(rest>0 ? " ＋ \(rest) 把" : "")
    }
}

struct ForgePrice:Equatable {
    let balance:Int
    let cost:Int
    var amount:Int {cost / Budget.unit}
    init?(_ text:String) {
        let parts=text.split(separator:"/",omittingEmptySubsequences:false)
        guard parts.count==2, let value=compactNumber(String(parts[1])), Budget(value) != nil,
              let n=oreNumber(text,divisor:value) else{return nil}
        balance=n
        cost=value
    }
}

struct Halt: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}
func say(_ s: String) {
    print(s)
    fflush(stdout)
    DispatchQueue.main.async { if let p=PanelLink.current, p.isActive {p.notice(s)} }
}
func pause(_ seconds: Double) async throws {
    try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
}
func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> CGRect {
    CGRect(x: x, y: y, width: w, height: h)
}
struct Line {
    let text: String
    let x: CGFloat
    let y: CGFloat
}
func recognize(_ im: CGImage, chinese: Bool = false) -> [Line] {
    autoreleasepool {
        let r = VNRecognizeTextRequest()
        r.recognitionLevel = .accurate
        r.recognitionLanguages = chinese ? ["zh-Hans","en-US"] : ["en-US"]
        r.usesLanguageCorrection = false
        r.minimumTextHeight = 0.007
        do { try VNImageRequestHandler(cgImage: im, options: [:]).perform([r]) }
        catch { return [] }
        return (r.results ?? []).compactMap { item in
            guard let top = item.topCandidates(1).first else { return nil }
            let t = top.string.folding(options: [.widthInsensitive], locale: nil)
                .filter { !$0.isWhitespace }
            return Line(text:t, x:item.boundingBox.midX * CGFloat(im.width),
                        y:(1 - item.boundingBox.midY) * CGFloat(im.height))
        }
    }
}
func compactNumber(_ str: String) -> Int? {
    guard !str.isEmpty, str.count <= 9, str.first != "0" || str.count == 1 else { return nil }
    let s = str.replacingOccurrences(of:",", with:"")
    if str.contains(",") {
        let pieces = str.split(separator:",",omittingEmptySubsequences:false)
        guard pieces.count == 2, (1...3).contains(pieces[0].count), pieces[1].count == 3 else { return nil }
    }
    guard s.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return Int(s)
}
func oreNumber(_ text: String, divisor: Int?) -> Int? {
    let parts = text.split(separator:"/", omittingEmptySubsequences:false)
    if let divisor {
        guard parts.count == 2, compactNumber(String(parts[1])) == divisor else {return nil}
    } else if parts.count != 1 { return nil }
    guard let n = compactNumber(String(parts[0])), n <= 99999 else {return nil}
    return n
}
func money(_ txt: String) -> Double? {
    var s = txt.uppercased()
    let unit:[Character:Double] = ["K":1e3,"M":1e6,"B":1e9,"T":1e12,"万":1e4,"亿":1e8]
    var mult = 1.0
    if let c=s.last, let m=unit[c] { mult=m; s.removeLast() }
    guard !s.isEmpty, s.count <= 12, s.first != ".", s.last != "." else {return nil}
    if s.contains(",") {guard let n=compactNumber(s) else { return nil }; return Double(n)*mult}
    guard s.utf8.allSatisfy({(48...57).contains($0) || $0 == 46}),let n=Double(s),n>=0,n.isFinite else {return nil}
    return n*mult
}

struct RGB {
    let r,g,b:Int
    var white:Bool { min(r,g,b)>190 && max(r,g,b)-min(r,g,b)<58 }
    var red:Bool { r>173 && g<107 && b<122 && r-g>95 }
    var dark:Bool { r<90 && g<83 && b<111 }
    var purple:Bool { b>110 && b-r>46 && b-g>65 && r>51 }
    var gold:Bool { r>195 && g>123 && b<120 && r-b>96 }
    var orange:Bool { r>190 && (91...185).contains(g) && b<99 }
    var cyan:Bool { r<179 && g>139 && b>178 && b-r>68 }
    var green:Bool { g>147 && g-r>29 && g-b>32 }
}
struct Raster {
    let pixels:[UInt8]
    let image:CGImage
    static let width=828, height=1472
    // box 指以左上为原点的实际游戏区域，允许离线样本的边缘被裁切。
    init(_ input: CGImage, box:CGRect) throws {
        let w=Self.width, h=Self.height
        guard box.width>0,box.height>0,let space = CGColorSpace(name:CGColorSpace.sRGB),
              let c=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:4*w,
                space:space, bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { throw Halt("无法建立本地识别画面") }
        let sx=CGFloat(w)/box.width,sy=CGFloat(h)/box.height
        c.interpolationQuality = .high
        c.draw(input,in:CGRect(x:-box.minX*sx,y:CGFloat(h)+(box.minY-CGFloat(input.height))*sy,
             width:CGFloat(input.width)*sx,height:CGFloat(input.height)*sy))
        guard let im=c.makeImage(), let ptr=c.data else {throw Halt("画面无效")}
        self.image=im
        self.pixels=Array(UnsafeBufferPointer(start:ptr.assumingMemoryBound(to:UInt8.self),count:w*h*4))
    }
    func pixel(_ x:Int, _ y:Int) -> RGB {
        let i=(y*828+x)*4
        return RGB(r:Int(pixels[i]),g:Int(pixels[i+1]),b:Int(pixels[i+2]))
    }
    func ratio(_ box:CGRect, _ hit:(RGB)->Bool) -> Double {
        var n=0,k=0
        for y in Int(box.minY)..<Int(box.maxY) {
            for x in Int(box.minX)..<Int(box.maxX) {
                n+=1
                if hit(pixel(x,y)) { k+=1 }
            }
        }
        return Double(k)/Double(max(1,n))
    }
    func lines(_ box:CGRect) -> [Line] {
        guard let piece=image.cropping(to:box) else{return []}
        return recognize(piece,chinese:true).map {Line(text:$0.text,x:$0.x+box.minX,y:$0.y+box.minY)}
    }
    // 同一块计数区分原图、去背景两种方法读取，不能解析时不猜数值。
    func readNumber(_ box:CGRect, divisor:Int?, includeRed:Bool=false) -> Int? {
        readDigits(box,includeRed:includeRed,parse:{oreNumber($0,divisor:divisor)})
    }
    func readDigits<T>(_ box:CGRect, includeRed:Bool, parse convert:(String)->T?) -> T? {
        let scale=3, border=18
        let w=Int(box.width)*scale + 2*border,h=Int(box.height)*scale + 2*border
        func parse(_ im:CGImage)->T? {
            let parts=recognize(im).filter { abs($0.y - CGFloat(im.height)/2) < CGFloat(im.height)*0.34 }
            guard !parts.isEmpty, parts.count<=4 else {return nil}
            return convert(parts.sorted{$0.x < $1.x}.map{$0.text}.joined())
        }
        guard let crop=image.cropping(to:box) else {return nil}
        if let n=parse(crop) { return n }
        guard let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                     space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue),
              let ptr=ctx.data else {return nil}
        let stride=ctx.bytesPerRow, b=ptr.assumingMemoryBound(to:UInt8.self)
        memset(ptr,255,h*stride)
        for y in 0..<Int(box.height) {
            for x in 0..<Int(box.width) {
                let c=pixel(x+Int(box.minX),y+Int(box.minY))
                if (min(c.r,c.g,c.b)>204 && max(c.r,c.g,c.b)-min(c.r,c.g,c.b)<43) || (includeRed && c.red) {
                    for j in 0..<scale {
                        let start=(border+y*scale+j)*stride+border+x*scale
                        for i in 0..<scale { b[start+i]=0 }
                    }
                }
            }
        }
        guard let img=ctx.makeImage() else {return nil}
        return parse(img)
    }
}

enum Page:String { case sleep="省电冒险", adventure="冒险", forge="打造", talents="战斗天赋", enhance="强化其他页", unknown="未识别" }
enum Price {case red, white, unsure}
struct Talent:CustomStringConvertible {
    let gold:Double?
    let prices:[Double?]
    let colors:[Price]
    var choice:Int? {
        guard let g=gold else{return nil}
        for i in 0..<2 {
            if colors[i] == .red {continue}
            guard colors[i] == .white, let p=prices[i], p>0, p<=g else {return nil}
            return i
        }
        return nil
    }
    var description:String {
        func num(_ n:Double?)->String { n.map{String(format:"%.0f",$0)} ?? "?" }
        let reason = choice.map{ "优先" + Rule.names[$0] } ??
            (colors.allSatisfy{$0 == .red} ? "两项都标红，跳过" : "金额或颜色不足以确认，跳过")
        return "金币 \(num(gold))，攻击 \(num(prices[0]))，生命 \(num(prices[1]))，\(reason)"
    }
}
struct ViewState {
    let page:Page
    var ore:Int?=nil
    var talent:Talent?=nil
    var canForge=false
    var amount:Int?=nil
    var text:String {
        let detail=talent.map{" · "+$0.description} ?? ""
        let count=ore.map{" · 矿石 \($0)"} ?? ""
        let batch=amount.map{" · ×\($0) / \($0*Budget.unit)"+(canForge ? " 已核对" : " 待核对")} ?? ""
        return page.rawValue + count + detail + batch
    }
}

extension Raster {
    // 每个页面都先检查选中栏和独有的视觉标记。不能只按窗口中的固定位置点击。
    func selected(_ x:Int) -> Bool {
        let band=rect(x-64,1332,128,119)
        return ratio(band,{$0.purple})>0.21
    }
    func star(_ x:Int) -> Bool {
        ratio(rect(x-16,1171,32,39),{$0.gold})>0.11
    }
    var savingButton:Bool {
        ratio(rect(22,851,79,75),{$0.green})>0.075 &&
        ratio(rect(35,902,58,29),{$0.white})>0.024
    }
    func rowPrice(_ y:Int)->Price {
        guard ratio(rect(515,y-25,145,50),{$0.orange})>0.46 else{return .unsure}
        let label=rect(567,y-15,88,30)
        if ratio(label,{$0.red})>0.033 {return .red}
        if ratio(label,{$0.white})>0.032 {return .white}
        return .unsure
    }
    func talentPanel()->Talent? {
        let ll=lines(rect(65,63,694,569))
        func has(_ word:String,_ x:CGFloat,_ y:CGFloat,_ err:CGFloat)->Bool {
            ll.contains{$0.text.contains(word) && abs($0.y-y)<16 && abs($0.x-x)<err}
        }
        guard has("战斗天赋",414,292,47), has(Rule.names[0],327,392,57),
              has(Rule.names[1],332,531,60) else{return nil}
        let prices=lines(rect(493,352,196,249))
        let wallet=lines(rect(314,77,204,62))
        func number(_ x:CGFloat,_ y:CGFloat,_ radius:CGFloat)->Double? {
            let local = y<150 ? wallet : prices
            let matches=local.filter{abs($0.x-x)<radius && abs($0.y-y)<19}.compactMap{money($0.text)}
            return matches.count==1 ? matches[0] : nil
        }
        return Talent(gold:number(425,107,52),
                      prices:[number(608,407,39),number(608,546,39)],
                      colors:[rowPrice(407),rowPrice(546)])
    }
    // 只按底部总价计算数量，中央的 × 只是追加数（×8 对应实际批量 ×10）。
    func forgeState() -> ViewState? {
        let button=rect(241,1226,351,60)
        let blue=ratio(button,{$0.cyan})>0.35 &&
            ratio(rect(248,1230,45,50),{$0.cyan})>0.58 &&
            ratio(rect(543,1230,45,50),{$0.cyan})>0.58
        let yellow=ratio(button,{$0.gold})>0.36 &&
            ratio(rect(248,1230,45,50),{$0.gold})>0.52 &&
            ratio(rect(543,1230,45,50),{$0.gold})>0.52
        guard blue != yellow else {return nil}
        let automatic=star(149) && star(372)
        let checked=star(551)
        let controls=ratio(rect(319,591,50,48),{$0.white})>0.41 &&
            ratio(rect(458,591,50,48),{$0.white})>0.39 &&
            ratio(rect(378,594,72,40),{$0.dark})>0.40
        let area=lines(rect(100,1160,642,150))
        let label=area.filter{abs($0.y-1189)<17 && $0.x>555}.sorted{$0.x<$1.x}.map{$0.text}.joined().lowercased()
            .replacingOccurrences(of:"×",with:"x")
        let priceText=area.filter{abs($0.y-1258)<17 && $0.x>328 && $0.x<553}.sorted{$0.x<$1.x}.map{$0.text}.joined()
        let viaLabel=ForgePrice(priceText)
        let viaDigits=readDigits(rect(334,1231,218,55),includeRed:true,parse:ForgePrice.init)
        if let first=viaLabel, let second=viaDigits, first != second {return ViewState(page:.forge)}
        guard let bill=viaDigits ?? viaLabel else{return ViewState(page:.forge)}
        let n=bill.amount
        let marked=label.contains("批量") && label.hasSuffix("x\(n)")
        let matched=n==1 ? (yellow && !checked && !controls) : (blue && checked && controls && marked)
        return ViewState(page:.forge,ore:bill.balance,canForge:automatic && matched,amount:n)
    }
    func evaluate() -> ViewState {
        let unknown=ViewState(page:.unknown)
        if ratio(rect(245,1124,335,60),{$0.gold})>0.48 &&
           ratio(rect(166,355,81,80),{$0.cyan})>0.115 {
            let title = lines(rect(214,1063,400,154)).map{$0.text}.joined()
            if title.contains("返回正常模式") || title.contains("省电模式运行") {
                let qty=readNumber(rect(321,355,198,67),divisor:nil)
                return ViewState(page:.sleep,ore:qty)
            }
        }
        let selectedTabs=[150,414,549].filter{selected($0)}
        guard selectedTabs.count==1 else{return unknown}
        switch selectedTabs[0] {
        case 549:
            guard savingButton,ratio(rect(278,1269,65,51),{$0.cyan})>0.065 else{return unknown}
            let n=readNumber(rect(352,1273,132,40),divisor:500)
            return ViewState(page:.adventure,ore:n)
        case 414: return forgeState() ?? unknown
        case 150:
            guard ratio(rect(86,1227,107,74),{$0.orange || $0.gold})>0.24 else {
                // 如果停在其他子页，只认含“天赋”的同一行标签。
                let tabs=lines(rect(76,1218,673,100))
                if tabs.contains(where:{$0.text.contains("天赋") && $0.x<203}) &&
                   tabs.contains(where:{$0.text.contains("技能") || $0.text.contains("宝石")}) {
                    return ViewState(page:.enhance)
                }
                return unknown
            }
            if let v=talentPanel() {return ViewState(page:.talents,talent:v)}
            return unknown
        default: return unknown
        }
    }
    func blankOnResult() -> CGPoint? {
        // 仅在刚发起打造、出现明确结算提示且原按钮已消失或被遮住时调用。
        // 「收取」和打造按钮几乎重合。先排除底栏和批量开关，再核对收取、跳过动画两处独立文字。
        guard !selected(414), !selected(150), !selected(549) else {return nil}
        if ratio(rect(239,1237,346,48),{$0.cyan})>0.56,
           lines(rect(215,1200,420,125)).contains(where:{$0.text=="收取" && abs($0.x-414)<29 && abs($0.y-1263)<20}),
           lines(rect(275,1311,295,88)).contains(where:{$0.text.contains("跳过动画")}) {
            return CGPoint(x:414,y:1261)
        }
        let words=lines(rect(20,95,788,1264)).map{$0.text}.joined()
        let danger=["购买","支付","充值","钻石不足","矿石不足","金币不足","网络异常","是否","确认消耗","观看广告","重新登录","重试","背包已满","去兑换","未解锁"]
        guard !danger.contains(where:{words.contains($0)}) else{return nil}
        let explicit=["点击空白","空白处","点击任意","点击屏幕继续","点击继续","点击关闭","轻触屏幕","点空白","点击其他区域","点任意位置"]
        let outcomes=["锻造成功","打造成功","本次锻造","本次打造","恭喜获得","获得武器","打造结果","锻造结果","鉴定结果","鉴定成功","打磨成功","获得奖励","打造完成","锻造完成","武器展示"]
        let hidden=ratio(rect(244,1223,341,65),{$0.cyan})<0.15 && !selected(414)
        guard explicit.contains(where:{words.contains($0)}) || (hidden && outcomes.contains(where:{words.contains($0)})) else {return nil}
        // 这些点在原打造页也不与购买、使用、回收、锻造等控件重合。
        for (x,y) in [(45,1086),(775,1086),(48,960),(779,960),(56,1145),(773,1145),(42,842),(783,842)] {
            let area=rect(x-25,y-26,50,52)
            if ratio(area,{$0.dark})>0.992 && ratio(area,{$0.gold || $0.cyan || $0.red || $0.white})==0 {
                return CGPoint(x:x,y:y)
            }
        }
        return nil
    }
}
func offline(_ name:String) throws -> Raster {
    let file=URL(fileURLWithPath:name)
    guard let data=CGImageSourceCreateWithURL(file as CFURL,nil),
          let im=CGImageSourceCreateImageAtIndex(data,0,nil) else {throw Halt("无法读取图片 "+name)}
    let w=CGFloat(im.width), h=CGFloat(im.height)
    var box=CGRect(x:w-h*9/16,y:0,width:h*9/16,height:h)
    if abs(w/h-1656.0/1560)<0.01 || abs(w/h-828.0/1560)<0.01 {
        let ww=h*828.0/1560
        box=CGRect(x:w-ww,y:h-ww*16/9,width:ww,height:ww*16/9)
    } else if abs(w/h-9.0/16)>0.005 {
        // 手工截取的部分图片可用标题定位，仅限 --image 离线读图。
        let text=recognize(im,chinese:true)
        let q:CGFloat = w<700 ? 0.5 : 1
        if let t=text.first(where:{$0.text=="战斗天赋"}) {
            box=CGRect(x:t.x-414*q,y:t.y-292*q,width:828*q,height:1472*q)
        } else if let t=text.first(where:{$0.text.contains("返回正常模式")}) {
            box=CGRect(x:t.x-415*q,y:t.y-1156*q,width:828*q,height:1472*q)
        }
    }
    return try Raster(im,box:box)
}

struct WatchedWindow {
    let id:CGWindowID
    let pid:pid_t
    let bounds:CGRect
    let game:CGRect
    static let bundles:Set<String>=["com.tencent.xinWeChat","com.tencent.flue.WeApp","com.tencent.flue.WeChatAppEx"]
    init(_ w:SCWindow) throws {
        guard let app=w.owningApplication else {throw Halt("无法识别微信窗口的所属应用")}
        id=w.windowID
        pid=app.processID
        bounds=w.frame
        let side=(bounds.height-44)*9/16
        let n = bounds.width/side
        guard side>=296, side<1500,abs(n-1)<0.043 || abs(n-2)<0.043 else {
            throw Halt("窗口比例与截图不符。请恢复微信小游戏原始窗口大小后重试。")
        }
        let width=bounds.width/(n>1.5 ? 2 : 1)
        let height=width*16/9
        guard abs(height-(bounds.height-44))<6 else {throw Halt("游戏窗口比例变化，暂停操作。")}
        game=CGRect(x:bounds.maxX-width,y:bounds.maxY-height,width:width,height:height)
    }
    func global(_ p:CGPoint)->CGPoint {
        CGPoint(x:game.minX + p.x/828*game.width,y:game.minY + p.y/1472*game.height)
    }
    func same(_ w:WatchedWindow)->Bool {
        id==w.id && pid==w.pid && bounds.equalTo(w.bounds)
    }
    func exposed(_ p:CGPoint)->Bool {
        guard game.contains(p), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let wins=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] else{return false}
        for item in wins {
            guard let rectDict=item[kCGWindowBounds as String] as? [String:Any],
                  let frame=CGRect(dictionaryRepresentation:rectDict as CFDictionary),
                  frame.contains(p), (item[kCGWindowAlpha as String] as? Double ?? 1)>0.01 else{continue}
            // 部分系统在顶层保留透明的整屏截屏和程序坞窗口。只对已识别的整屏层例外，
            // 另做辅助功能命中检测，仍然阻止实际挡住落点的窗口和菜单。
            let layer=item[kCGWindowLayer as String] as? Int ?? -1
            let appID=item[kCGWindowOwnerPID as String] as? Int32 ?? -1
            if (layer==20 || layer==24), frame.contains(bounds),
               let bundle=NSRunningApplication(processIdentifier:appID)?.bundleIdentifier,
               ["com.apple.dock","com.apple.screencaptureui"].contains(bundle) {continue}
            if AXIsProcessTrusted() {
                var element:AXUIElement?
                if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(p.x),Float(p.y),&element) == .success,
                   let hit=element {
                    var owner:pid_t=0
                    if AXUIElementGetPid(hit,&owner) == .success && owner != pid {
                        // 小游戏内容由微信嵌入的 AppEx / WeApp 进程提供。
                        // 外层窗口仍须逐点核验微信同一窗口编号、进程和边界。
                        guard let nested=NSRunningApplication(processIdentifier:owner),
                              let name=nested.bundleIdentifier,
                              ["com.tencent.flue.WeChatAppEx","com.tencent.flue.WeApp"].contains(name),
                              let outer=NSRunningApplication(processIdentifier:pid)?.bundleURL?.path,
                              nested.executableURL?.path.hasPrefix(outer+"/Contents/")==true else{return false}
                    }
                }
            }
            return (item[kCGWindowNumber as String] as? UInt32)==id &&
              (item[kCGWindowOwnerPID as String] as? Int32)==pid &&
              abs(frame.minX-bounds.minX)<1.1 && abs(frame.minY-bounds.minY)<1.1 &&
              abs(frame.width-bounds.width)<1.1 && abs(frame.height-bounds.height)<1.1
        }
        return false
    }
}
struct Capture {
    let window:WatchedWindow
    let raster:Raster
    let at:Double
    let view:ViewState
    var age:Double {ProcessInfo.processInfo.systemUptime-at}
    static func take() async throws -> Capture {
        let timeout=DispatchWorkItem {
            say("停止 · 系统读屏超时。不会重试点击，请确认当前游戏状态。")
            _exit(2)
        }
        DispatchQueue.global(qos:.userInitiated).asyncAfter(deadline:.now()+11,execute:timeout)
        defer {timeout.cancel()}
        let current=try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
        let found=current.windows.filter{ w in
            w.title?.trimmingCharacters(in:.whitespacesAndNewlines)=="兵器王者" &&
            w.windowLayer==0 && w.isOnScreen &&
            WatchedWindow.bundles.contains(w.owningApplication?.bundleIdentifier ?? "")
        }
        guard found.count==1,let w=found.first else {
            throw Halt(found.isEmpty ? "未找到可见的「兵器王者」窗口。请打开游戏并取消最小化。" : "有多个同名游戏窗口，请只保留一个。")
        }
        let win=try WatchedWindow(w)
        let filter=SCContentFilter(desktopIndependentWindow:w)
        let c=SCStreamConfiguration()
        c.showsCursor=false
        c.ignoreShadowsSingleWindow=true
        c.width=Int((win.bounds.width*2).rounded())
        c.height=Int((win.bounds.height*2).rounded())
        let im=try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:c)
        let now=ProcessInfo.processInfo.systemUptime
        let sx=CGFloat(im.width)/win.bounds.width,sy=CGFloat(im.height)/win.bounds.height
        let box=CGRect(x:(win.game.minX-win.bounds.minX)*sx,y:(win.game.minY-win.bounds.minY)*sy,
                       width:win.game.width*sx,height:win.game.height*sy)
        let img=try Raster(im,box:box)
        return Capture(window:win,raster:img,at:now,view:img.evaluate())
    }
}

struct Scene {
    let view:ViewState
    var blank:CGPoint?=nil
    var frame:Capture?=nil
}
enum Tap:Equatable {
    case wake, forgeTab, forge(Int), batchToggle, more, less, dismiss, enhancements, talentsTab, upgrade(Int), adventure, save
    func point(_ s:Scene)->CGPoint? {
        let v=s.view
        switch self {
        case .wake where v.page == .sleep: return CGPoint(x:414,y:1156)
        case .forgeTab where v.page == .adventure: return CGPoint(x:414,y:1415)
        case .batchToggle where v.page == .forge && v.canForge && v.amount != nil:
            return CGPoint(x:550,y:1189)
        case .more where v.page == .forge && v.canForge && (2..<10).contains(v.amount ?? 0):
            return CGPoint(x:485,y:614)
        case .less where v.page == .forge && v.canForge && (v.amount ?? 0)>2:
            return CGPoint(x:343,y:614)
        case .forge(let n) where v.page == .forge && v.canForge && v.amount==n &&
                 (1...10).contains(n) && (v.ore ?? 0)>=n*Budget.unit:
            return CGPoint(x:418,y:1258)
        case .dismiss where v.page == .unknown: return s.blank
        case .enhancements where v.page == .forge: return CGPoint(x:150,y:1420)
        case .talentsTab where v.page == .enhance: return CGPoint(x:140,y:1268)
        case .upgrade(let i) where (0...1).contains(i) && v.page == .talents && v.talent?.choice==i:
            return CGPoint(x:590,y:i==0 ? 407 : 546)
        case .adventure where [.forge,.talents,.enhance].contains(v.page): return CGPoint(x:549,y:1416)
        case .save where v.page == .adventure: return CGPoint(x:62,y:891)
        default: return nil
        }
    }
}
protocol GameIO:AnyObject {
    func see(_ delay:Double, result:Bool) async throws ->Scene
    func send(_ tap:Tap, _ scene:Scene) async throws
    func report(_ s:String)
}
func checkStop() throws {
    try Task.checkCancellation()
    guard let mouse=CGEvent(source:nil)?.location else{throw Halt("无法确认鼠标位置")}
    if (abs(mouse.x)<7 && abs(mouse.y)<7) || CGEventSource.keyState(.combinedSessionState,key:53) {
        throw Halt("已按停止指令退出")
    }
}
final class Game:GameIO {
    let target:WatchedWindow
    init(_ t:WatchedWindow) {target=t}
    func see(_ delay:Double, result:Bool=false) async throws ->Scene {
        try await pause(delay)
        try checkStop()
        let s=try await Capture.take()
        guard target.same(s.window) else {throw Halt("窗口位置、大小或进程改变，已停止。")}
        let blank:CGPoint? = result && s.view.page == .unknown ? s.raster.blankOnResult() : nil
        return Scene(view:s.view,blank:blank,frame:s)
    }
    // 遮挡时仅等待。只允许重新确认尚未发出的操作，不重试已点击的消费。
    func send(_ tap:Tap, _ original:Scene) async throws {
        try checkStop()
        guard let local=tap.point(original),let source=original.frame,target.same(source.window),source.age<2.2 else {
            throw Halt("按钮或画面已经改变，已停止。")
        }
        let point=target.global(local)
        if target.exposed(point) {
            try click(tap,original)
            return
        }
        report("游戏窗口被遮挡。等待最多 30 秒，请把游戏切到前台。")
        var raised=false
        for _ in 0..<30 {
            try await pause(1)
            try checkStop()
            if !target.exposed(point) {
                if !raised && idleForSwitch() {
                    let capture=try await Capture.take()
                    guard target.same(capture.window),capture.view.page==original.view.page else{throw Halt("等待时游戏页面已改变。")}
                    try checkStop()
                    raised=await bringGameForward(target)
                }
                continue
            }
            var refreshed=original
            for _ in 0..<2 {
                refreshed=try await see(0.32,result:tap == .dismiss)
                let old=original.view, now=refreshed.view
                guard now.page==old.page, tap.point(refreshed)==local,now.amount==old.amount else{
                    throw Halt("恢复前台后，页面或批量已经变化。请检查游戏状态。")
                }
                if case .upgrade = tap {
                    guard old.talent?.gold==now.talent?.gold,old.talent?.prices==now.talent?.prices else{
                        throw Halt("等待期间余额或天赋价格变化，已停止升级。")
                    }
                }
                if case .forge = tap {
                    guard old.ore==now.ore, now.canForge else{throw Halt("等待期间矿石或锻造设置变化，未继续。")}
                }
            }
            try click(tap,refreshed)
            return
        }
        throw Halt("游戏窗口仍有遮挡，已停止。请检查当前页面后再开始。")
    }
    private func click(_ tap:Tap, _ scene:Scene) throws {
        try checkStop()
        guard let c=scene.frame, let local=tap.point(scene), target.same(c.window), c.age<2.2 else {
            throw Halt("画面过期或按钮状态不符合要求，未继续点击。")
        }
        let p=target.global(local)
        guard CGPreflightPostEventAccess(), target.exposed(p),
              !CGEventSource.buttonState(.combinedSessionState,button:.left),
              !CGEventSource.buttonState(.combinedSessionState,button:.right),
              CGEventSource.flagsState(.combinedSessionState).intersection([.maskCommand,.maskControl,.maskAlternate,.maskShift]).isEmpty else {
            throw Halt("游戏不在前台、操作位置被遮挡或正在使用鼠标键盘，已停止。")
        }
        guard let move=CGEvent(mouseEventSource:nil,mouseType:.mouseMoved,mouseCursorPosition:p,mouseButton:.left),
              let down=CGEvent(mouseEventSource:nil,mouseType:.leftMouseDown,mouseCursorPosition:p,mouseButton:.left),
              let up=CGEvent(mouseEventSource:nil,mouseType:.leftMouseUp,mouseCursorPosition:p,mouseButton:.left) else{
            throw Halt("无法创建点击事件")
        }
        move.post(tap:.cghidEventTap)
        usleep(55000)
        guard target.exposed(p), let cursor=CGEvent(source:nil)?.location, hypot(cursor.x-p.x,cursor.y-p.y)<4 else {
            throw Halt("落点发生变化，取消点击。")
        }
        down.setIntegerValueField(.mouseEventClickState,value:1)
        up.setIntegerValueField(.mouseEventClickState,value:1)
        try checkStop()
        down.post(tap:.cghidEventTap)
        usleep(52000)
        up.post(tap:.cghidEventTap)
    }
    func report(_ s:String){say(s)}
}

// 一轮内所有消费都要求两帧核对。每批发出一次，未观察到相符的扣矿绝不重发。
func closeReads(_ first:Int,_ second:Int,allowance:Int=120)->Bool {
    second>=first && second-first<=allowance
}
func ready(_ a:ViewState,_ b:ViewState,threshold:Int=5000)->Bool {
    guard a.page == b.page, [.adventure,.sleep].contains(a.page),
          let x=a.ore, let y=b.ore else{return false}
    return x>=threshold && closeReads(x,y)
}
func receipt(_ before:Int,_ after:Int,cost:Int)->Bool {
    // 打造期间可能同步获得少量矿石。异常扣款、无扣款及超过单批的扣款都停止。
    (cost-180...cost).contains(before-after)
}
struct Cycle {
    let io:GameIO
    let maxUpgrades:Int
    let plan:Budget
    init(io:GameIO,maxUpgrades:Int,plan:Budget = .standard) {
        self.io=io
        self.maxUpgrades=maxUpgrades
        self.plan=plan
    }
    func waitFor(_ accepted:[Page], initial:Double=0.95) async throws -> Scene {
        for i in 0..<9 {
            let s=try await io.see(i==0 ? initial : 0.48,result:false)
            if accepted.contains(s.view.page){return s}
        }
        throw Halt("没有确认页面「"+accepted.map{$0.rawValue}.joined(separator:"或")+"」。请检查弹窗、布局或网络。")
    }
    func afterForge(_ before:Int,cost:Int) async throws ->Scene {
        var collected=false
        var blankUsed=false
        var old:Int?
        for i in 0..<22 {
            let s=try await io.see(i==0 ? 1.8 : 0.67,result:!blankUsed)
            if s.view.page == .unknown, let candidate=s.blank, !blankUsed, !(collected && candidate.x==414) {
                let again=try await io.see(0.36,result:true)
                if again.view.page == .unknown, let key=again.blank, key==s.blank {
                    io.report(key.x==414 ? "已核对收取页，收取本批。" : "已核对结果页，点空白继续。")
                    try await io.send(.dismiss,again)
                    if key.x==414 {collected=true} else {blankUsed=true}
                    old=nil
                }
                continue
            }
            if s.view.page == .forge,let n=s.view.ore,receipt(before,n,cost:cost) {
                if let prior=old,closeReads(prior,n) {return s}
                old=n
            } else {old=nil}
            if i==7 {io.report("等待结算。若结果页没有文字提示，可手动点一次空白处。请勿再次打造。")}
        }
        throw Halt("未确认结算或扣矿数。已停止，不会补点。请先查看游戏结果。")
    }
    func confirmUpgrade(_ old:Talent,_ i:Int) async throws ->Scene {
        guard let g=old.gold,let cost=old.prices[i] else {throw Halt("金币价格不明")}
        for k in 0..<9 {
            let s=try await io.see(k==0 ? 0.9 : 0.5,result:false)
            if let now=s.view.talent?.gold {
                let delta=g-now
                let tolerance=max(2.0,cost*0.10)
                if delta>0 && abs(delta-cost)<=tolerance {return s}
            }
        }
        throw Halt("未核实金币扣减，停止以免重复升级。请检查提示或余额。")
    }
    func setBatch(_ target:Int,starting scene:Scene,remaining:Int,baseline:Int) async throws ->Scene {
        guard (1...10).contains(target) else{throw Halt("批量目标无效")}
        var current=scene
        var from:Int?
        var changes=0
        var waits=0
        while true {
            let v=current.view
            guard v.page == .forge else{throw Halt("调整时已离开打造页，停止。")}
            guard v.canForge, let n=v.amount,let balance=v.ore,
                  balance>=remaining,closeReads(baseline,balance,allowance:320) else {
                guard waits<5 else{throw Halt("未确认矿石总价、批量数或自动设置。请检查自动打磨和自动鉴定，未发起本批。")}
                waits+=1
                current=try await io.see(0.42,result:false)
                continue
            }
            if let old=from,old==n {
                guard waits<4 else{throw Halt("数量没有变化，已停止。请检查游戏批量上限。")}
                waits+=1
                current=try await io.see(0.33,result:false)
                continue
            }
            if let old=from, min(n,old)>1 && abs(old-n) != 1 {
                throw Halt("批量变化异常，已停止。")
            }
            if n==target {
                let fresh=try await io.see(0.4,result:false)
                let b=fresh.view
                if b.page == .forge,b.canForge,b.amount==target,let second=b.ore,closeReads(balance,second),second>=remaining {
                    return fresh
                }
                guard waits<5 else{throw Halt("连续两次识别不一致，已停止。")}
                waits+=1
                current=fresh
                continue
            }
            guard changes<20 else{throw Halt("无法调到指定数量，未开始本批。")}
            let action:Tap
            if n==1 || target==1 {action = .batchToggle}
            else { action = n<target ? .more : .less }
            io.report("调整批量 · 已选 \(n) 把，目标 \(target) 把")
            try await io.send(action,current)
            changes+=1
            from=n
            waits=0
            current=try await io.see(0.32,result:false)
        }
    }
    func play(_ entry:Scene) async throws {
        guard [.sleep,.adventure].contains(entry.view.page),let baseline=entry.view.ore,baseline>=plan.ore else {
            throw Halt("尚未确认冒险页达到 \(plan.ore) 矿石")
        }
        var current=entry
        if entry.view.page == .sleep {
            try await io.send(.wake,current)
            current=try await waitFor([.adventure])
        }
        try await io.send(.forgeTab,current)
        current=try await waitFor([.forge])
        var last=baseline
        var spent=0
        for n in plan.order {
            let cost=n*Budget.unit
            let check=try await setBatch(n,starting:current,remaining:plan.ore-spent,baseline:last)
            guard let before=check.view.ore,spent+cost<=plan.ore else{throw Halt("无法确认本批预算。")}
            io.report("矿石 \(before) · 已核对 ×\(n)，本批消耗 \(cost) 矿石。")
            try await io.send(.forge(n),check)
            current=try await afterForge(before,cost:cost)
            guard let balance=current.view.ore else{throw Halt("读不到结算余额。")}
            last=balance
            spent+=cost
            io.report("已收取 \(spent/Budget.unit)/\(plan.weapons) 把，剩余 \(balance) 矿石。")
        }
        if maxUpgrades>0 {
            try await io.send(.enhancements,current)
            current=try await waitFor([.talents,.enhance],initial:1.18)
            if current.view.page == .enhance {
                try await io.send(.talentsTab,current)
                current=try await waitFor([.talents])
            }
            for _ in 0..<maxUpgrades {
                guard let prior=current.view.talent else {throw Halt("未确认战斗天赋")}
                io.report(prior.description)
                guard let index=prior.choice else{break}
                let again=try await waitFor([.talents],initial:0.46)
                current=again
                guard let v=again.view.talent,v.choice==index,v.prices==prior.prices,v.gold==prior.gold else {
                    io.report("两次读取不一致，跳过本轮剩余升级。")
                    break
                }
                try await io.send(.upgrade(index),again)
                current=try await confirmUpgrade(v,index)
                io.report("已核实本次「"+Rule.names[index]+"」的金币消耗。")
            }
        }
        try await io.send(.adventure,current)
        current=try await waitFor([.adventure])
        try await io.send(.save,current)
        let home=try await waitFor([.sleep])
        let balance=home.view.ore.map{" · 矿石 \($0)"} ?? ""
        io.report("已完成 \(plan.weapons) 把，回到省电冒险"+balance)
    }
}

// 离线替身复用每一轮的逻辑，不创建系统事件。
final class Replay:GameIO {
    var page:Page
    var ore:Int
    var gold:Double
    var clicks:[Tap]=[]
    var amount=2
    var debit:Int?
    var multiplierOK=true,allowBlank=true,upgradeOK=true,stuck=false
    init(_ p:Page,_ ore:Int,_ gold:Double){page=p;self.ore=ore;self.gold=gold}
    func frame()->Scene {
        var s=Scene(view:ViewState(page:page,ore:ore,canForge:page == .forge && multiplierOK,amount:page == .forge ? amount : nil))
        if page == .talents {
            let v=Talent(gold:gold,prices:[113800,102700],colors:[gold>=113800 ? .white : .red,gold>=102700 ? .white : .red])
            s=Scene(view:ViewState(page:.talents,talent:v))
        } else if page == .unknown && allowBlank {s.blank=CGPoint(x:414,y:1261)}
        return s
    }
    func see(_ delay:Double, result:Bool) async throws -> Scene {frame()}
    func report(_ s:String) {}
    func send(_ t:Tap,_ s:Scene) throws {
        guard t.point(s) != nil else{throw Halt("自检发现不匹配的操作")}
        clicks.append(t)
        switch t {
        case .wake, .adventure: page = .adventure
        case .forgeTab, .dismiss: page = .forge
        case .batchToggle: if !stuck {amount = amount==1 ? 2 : 1}
        case .more: if !stuck {amount+=1}
        case .less: if !stuck {amount-=1}
        case .forge(let count): ore -= debit ?? count*Budget.unit;page = .unknown
        case .enhancements:page = .enhance
        case .talentsTab:page = .talents
        case .upgrade(let i): if upgradeOK {gold -= (i==0 ? 113800 : 102700)}
        case .save:page = .sleep
        }
    }
    var forged:[Int] {clicks.compactMap{if case let .forge(n) = $0 {return n};return nil}}
    var upgrades:[Int] {clicks.compactMap{if case let .upgrade(n) = $0 {return n};return nil}}
}
func selfTest() async throws {
    func verify(_ condition:Bool,_ hint:String) throws {
        if !condition {throw Halt("自检失败 · "+hint)}
    }
    func read(_ n:Int)->ViewState {ViewState(page:.adventure,ore:n)}
    try verify(!ready(read(4999),read(5004)) && ready(read(5000),read(5002)) && !ready(read(5300),read(5030)),"双帧门槛")
    try verify(ForgePrice("5,000/5000")?.amount==10 && ForgePrice("4167/4000")?.amount==8 && ForgePrice("5000/550")==nil && ForgePrice("S000/5000")==nil && ForgePrice("50001000")==nil,"批量总价")
    try verify(money("102.7K")==102700 && money("1.1M")==1100000 && money("102,7")==nil,"金额")
    try verify([0,-500,499,501,999,5200,100000].allSatisfy{Budget($0)==nil},"无效输入")
    for (i,start,amount,gold,priority) in [(1,Page.sleep,5000,150000.0,0),(2,.adventure,5123,105000.0,1),(3,.sleep,5600,62900.0,-1),(4,.adventure,10370,600000.0,0)] {
        let sim=Replay(start,amount,gold)
        sim.amount=[2,10,1,8][i-1]
        try await Cycle(io:sim,maxUpgrades:1).play(sim.frame())
        try verify(sim.page == .sleep && sim.ore==amount-5000 && sim.forged==[10] && sim.clicks.filter{$0 == .dismiss}.count==1 && sim.upgrades==(priority<0 ? [] : [priority]),"一次十把 \(i)")
        if i==2 {try verify(!sim.clicks.contains(.more) && !sim.clicks.contains(.less) && !sim.clicks.contains(.batchToggle),"保留 ×10")}
    }
    for n in 1...199 {
        let plan=Budget(500*n)!
        let sim=Replay(.sleep,plan.ore+167,176800)
        sim.amount=n%10+1
        try await Cycle(io:sim,maxUpgrades:0,plan:plan).play(sim.frame())
        try verify(sim.ore==167 && sim.upgrades.isEmpty && sim.forged==plan.order && sim.forged.count==(n+9)/10 && sim.page == .sleep,"可调数量 \(n)")
    }
    let multi=Replay(.adventure,5300,222000)
    try await Cycle(io:multi,maxUpgrades:3).play(multi.frame())
    try verify(multi.gold==5500 && multi.upgrades==[0,1],"再次核对优先级")
    for caseID in 0..<8 {
        let sim=Replay(.adventure,5000,150000)
        switch caseID {
        case 0:sim.debit=0
        case 1:sim.debit=500
        case 2:sim.debit=5500
        case 3:sim.allowBlank=false
        case 4:sim.multiplierOK=false
        case 5:sim.upgradeOK=false
        case 6:sim.stuck=true
        default:sim.ore=4999
        }
        var stopped=false
        do {try await Cycle(io:sim,maxUpgrades:3).play(sim.frame())} catch {stopped=true}
        try verify(stopped && sim.forged.count==([4,6,7].contains(caseID) ? 0 : 1) && sim.upgrades.count==(caseID==5 ? 1 : 0),"异常不补点 \(caseID)")
    }
    let mismatch=Replay(.forge,5000,10000)
    try verify(Tap.forge(10).point(mismatch.frame())==nil && Tap.dismiss.point(mismatch.frame())==nil,"错量与收取互斥")
    say("自检通过 · 5000 一次 ×10、199 档预算、攻击和生命优先级、收取、返回省电及异常停止。未实际点击。")
}
// 不记录输入内容。只在完整的空闲期后尝试把唯一同名的游戏窗口前置。
func idleForSwitch() -> Bool {
    let types:[CGEventType]=[.keyDown,.mouseMoved,.leftMouseDown,.rightMouseDown,.scrollWheel,.leftMouseDragged,.flagsChanged]
    return types.allSatisfy{CGEventSource.secondsSinceLastEventType(.hidSystemState,eventType:$0)>12}
}
@MainActor func bringGameForward(_ target:WatchedWindow) -> Bool {
    guard idleForSwitch(), AXIsProcessTrusted(),
          let app=NSRunningApplication(processIdentifier:target.pid),
          WatchedWindow.bundles.contains(app.bundleIdentifier ?? "") else{return false}
    let appAX=AXUIElementCreateApplication(target.pid)
    var value:CFTypeRef?
    guard AXUIElementCopyAttributeValue(appAX,kAXWindowsAttribute as CFString,&value) == .success,
          let wins=value as? [AXUIElement] else{return false}
    let games=wins.filter { win in
        var title:CFTypeRef?
        return AXUIElementCopyAttributeValue(win,kAXTitleAttribute as CFString,&title) == .success &&
          (title as? String)=="兵器王者"
    }
    guard games.count==1, idleForSwitch(),
          AXUIElementPerformAction(games[0],kAXRaiseAction as CFString) == .success else{return false}
    if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.pid {return app.activate(options:[])}
    return true
}
@MainActor func watch(loop:Bool, cap:Int,plan:Budget) async throws {
    guard CGPreflightPostEventAccess() else {
        throw Halt("请在系统设置 → 隐私与安全性 → 辅助功能中允许「终端」，重开终端后再试。")
    }
    say("请切到游戏窗口。脚本会在游戏内省电冒险，满 \(plan.ore) 后才打造。")
    say("等待时可使用其他应用。需要操作时，若已空闲 12 秒会尝试前置游戏，仅在落点无遮挡时点击。")
    say("移动鼠标到主屏左上角并保持可中止，或切回终端按 Ctrl+C。操作过程中请勿移动窗口。")
    say("\(plan.batches)，最多升级 \(cap) 次。请保持自动打磨、自动鉴定开启。")
    try await pause(4)
    var round=0
    var pinned:CGWindowID?
    var misses=0
    var lastRaise = -100.0
    var attempts=0
    while true {
        try checkStop()
        let s=try await Capture.take()
        if let id=pinned, s.window.id != id {throw Halt("游戏窗口已被替换。")}
        pinned=s.window.id
        let v=s.view
        guard [.adventure,.sleep].contains(v.page), let qty=v.ore else {
            misses+=1
            if misses>=10 {throw Halt("连续十次未读到冒险页的矿石。请检查页面或窗口尺寸后重新启动。")}
            say(v.text+" · 等待可读的冒险页面，不点击。")
            try await pause(3)
            continue
        }
        misses=0
        let shouldSave = v.page == .adventure && qty<plan.ore
        let startPoint = v.page == .sleep ? CGPoint(x:414,y:1156) : (shouldSave ? CGPoint(x:62,y:891) : CGPoint(x:414,y:1415))
        let accessible=s.window.exposed(s.window.global(startPoint))
        say(v.text+" / \(plan.ore)"+(accessible ? "" : " · 窗口未在前台或有遮挡，只读等待"))
        if qty<plan.ore && !shouldSave {
            try await pause(qty>=plan.ore-200 ? 3.0 : Rule.poll)
            continue
        }
        if !accessible {
            let now=ProcessInfo.processInfo.systemUptime
            if attempts<2 && now-lastRaise>30 && idleForSwitch() {
                attempts+=1; lastRaise=now
                try checkStop()
                if bringGameForward(s.window) {say("已请求前置游戏，重新确认画面。")}
                else {say("请把游戏窗口置于前台，脚本在等待，不会点击其他窗口。")}
            }
            try await pause(3)
            continue
        }
        attempts=0
        let io=Game(s.window)
        let again=try await io.see(0.85)
        if shouldSave {
            if again.view.page == .adventure,let n=again.view.ore, n<plan.ore,closeReads(qty,n) {
                try await io.send(.save,again)
                _=try await Cycle(io:io,maxUpgrades:cap,plan:plan).waitFor([.sleep])
                say("已切至游戏内省电冒险。")
            }
            continue
        }
        guard ready(v,again.view,threshold:plan.ore) else {say("矿石数量尚未稳定，稍后重读。");try await pause(3);continue}
        round+=1
        say("第 \(round) 轮开始")
        try await Cycle(io:io,maxUpgrades:cap,plan:plan).play(again)
        if !loop {return}
        try await pause(Rule.poll)
    }
}
extension NSColor {
    convenience init(gameRGB code:UInt32) {
        self.init(srgbRed:CGFloat((code>>16)&255)/255,green:CGFloat((code>>8)&255)/255,blue:CGFloat(code&255)/255,alpha:1)
    }
}
@MainActor final class Gauge:NSView {
    var value:CGFloat=0 {didSet {needsDisplay=true}}
    override func draw(_ dirtyRect:NSRect) {
        let round=NSBezierPath(roundedRect:bounds,xRadius:5,yRadius:5)
        NSColor(gameRGB:0x48566D).setFill();round.fill()
        if value>0 {
            NSGraphicsContext.saveGraphicsState()
            round.addClip()
            NSGradient(starting:NSColor(gameRGB:0x87A6FF),ending:NSColor(gameRGB:0x6AE0D1))?.draw(in:NSRect(x:0,y:0,width:bounds.width*min(value,1),height:bounds.height),angle:0)
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

@MainActor final class GamePanel:NSObject,NSWindowDelegate,NSTextFieldDelegate {
    let panel=NSWindow(contentRect:NSRect(x:0,y:0,width:430,height:618),styleMask:[.titled,.closable,.miniaturizable,.fullSizeContentView],backing:.buffered,defer:false)
    let content=NSView(frame:NSRect(x:0,y:0,width:430,height:618))
    let tint=NSColor(gameRGB:0x7FE1D2)
    let ink=NSColor(gameRGB:0xF2F5FF)
    let secondary=NSColor(gameRGB:0xB9C6DE)
    let accent=NSColor(gameRGB:0xFFC789)
    let gauge=Gauge(frame:NSRect(x:39,y:456,width:352,height:9))
    let oreField=NSTextField(string:"5000")
    var modeIndex=0
    var choices:[NSButton]=[]
    var presets:[NSButton]=[]
    let stepper=NSStepper()
    var qty:NSTextField!, left:NSTextField!, next:NSTextField!, calc:NSTextField!, status:NSTextField!, message:NSTextField!, capText:NSTextField!
    var go:NSButton!, stop:NSButton!, inspect:NSButton!
    var configurable:[NSControl]=[]
    var task:Task<Void,Never>?
    var seen:Int?
    var isActive=false
    var checking=false
    var goal:Budget? {
        let text=oreField.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let x=Int(text) else{return nil}
        return Budget(x)
    }
    func surface(_ frame:NSRect,_ bg:UInt32){
        let v=NSView(frame:frame)
        v.wantsLayer=true
        v.layer?.backgroundColor=NSColor(gameRGB:bg).cgColor
        v.layer?.cornerRadius=16
        content.addSubview(v)
    }
    @discardableResult func label(_ s:String,_ x:Int,_ y:Int,_ w:Int,_ h:Int,_ size:CGFloat,_ color:NSColor,_ weight:NSFont.Weight = .regular,_ right:Bool=false)->NSTextField {
        let v=NSTextField(labelWithString:s)
        v.frame=rect(x,y,w,h)
        v.font=NSFont.systemFont(ofSize:size,weight:weight)
        v.textColor=color
        v.alignment=right ? .right : .left
        v.maximumNumberOfLines=1
        v.lineBreakMode = .byTruncatingTail
        content.addSubview(v)
        return v
    }
    @discardableResult func btn(_ s:String,_ x:Int,_ y:Int,_ w:Int,_ h:Int,_ action:Selector,_ bg:UInt32=0x465572,_ size:CGFloat=14)->NSButton {
        let b=NSButton(title:s,target:self,action:action)
        b.frame=rect(x,y,w,h)
        b.isBordered=false
        b.wantsLayer=true
        b.layer?.backgroundColor=NSColor(gameRGB:bg).cgColor
        b.layer?.cornerRadius=9
        b.font=NSFont.systemFont(ofSize:size,weight:.semibold)
        b.contentTintColor=ink
        b.setButtonType(.momentaryChange)
        content.addSubview(b)
        return b
    }
    func build(){
        panel.appearance=NSAppearance(named:.darkAqua)
        panel.delegate=self
        panel.title="兵器王者 · 省电冒险"
        panel.isReleasedWhenClosed=false
        panel.titlebarAppearsTransparent=true
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground=true
        panel.backgroundColor=NSColor(gameRGB:0x242D40)
        panel.contentView=content
        content.wantsLayer=true
        content.layer?.backgroundColor=NSColor(gameRGB:0x242D40).cgColor
        label("兵器王者",23,548,162,36,25,ink,.bold)
        label("省电冒险",139,550,105,25,14,secondary,.medium)
        status=label("●  待机",240,551,165,24,14,tint,.semibold,true)
        surface(rect(21,427,388,112),0x323F59)
        label("当前矿石",38,505,165,20,13,secondary,.medium)
        qty=label("—",36,468,213,39,30,ink,.bold)
        qty.font=NSFont.monospacedDigitSystemFont(ofSize:30,weight:.bold)
        left=label("点击「检测」读取",198,473,194,24,13,tint,.medium,true)
        content.addSubview(gauge)
        next=label("每把消耗 500 矿石",39,432,348,18,12,secondary)
        surface(rect(21,204,388,210),0x303B52)
        label("攒到多少矿石开始打造",38,378,238,23,15,ink,.semibold)
        calc=label("10 把",265,377,127,25,17,accent,.bold,true)
        surface(rect(94,334,242,34),0x212A3D)
        oreField.frame=rect(99,335,232,30)
        oreField.drawsBackground=false
        oreField.font=NSFont.monospacedDigitSystemFont(ofSize:22,weight:.semibold)
        oreField.textColor=ink
        oreField.backgroundColor=NSColor(gameRGB:0x212A3D)
        oreField.isBezeled=false
        oreField.alignment = .center
        oreField.delegate=self
        oreField.target=self
        oreField.action=#selector(refresh)
        oreField.setAccessibilityLabel("触发矿石数量，500 的整数倍")
        content.addSubview(oreField)
        let minus=btn("−",38,334,48,34,#selector(adjust),0x465572,21)
        let plus=btn("+",344,334,48,34,#selector(adjust),0x465572,20)
        minus.tag = -500;plus.tag=500
        configurable=[minus,plus,oreField]
        for (i,n) in [1000,2500,5000,10000].enumerated(){
            let b=btn(String(n),38+91*i,294,81,28,#selector(preset),0x3B4A67,13)
            b.tag=n
            configurable.append(b)
            presets.append(b)
        }
        label("每轮最多升级",38,251,174,22,14,ink,.medium)
        capText=label("1 次",260,251,101,22,14,ink,.semibold,true)
        stepper.frame=rect(367,247,23,27)
        stepper.minValue=0;stepper.maxValue=20;stepper.increment=1;stepper.integerValue=1
        stepper.valueWraps=false;stepper.target=self;stepper.action=#selector(refresh)
        stepper.setAccessibilityLabel("每轮最多升级次数")
        content.addSubview(stepper)
        label("武器攻击优先，金币不足再升武器生命。设为 0 只打造。",38,217,360,22,12,secondary)
        let once=btn("执行一轮",21,161,192,32,#selector(switchRun),0x455E84)
        let repeatMode=btn("连续循环",217,161,192,32,#selector(switchRun),0x34425B)
        once.tag=0;repeatMode.tag=1
        choices=[once,repeatMode]
        configurable+=choices+[stepper]
        inspect=btn("检测",21,108,86,39,#selector(detect))
        go=btn("开始一轮",117,108,193,39,#selector(start),0x376BBA,15)
        stop=btn("停止",320,108,89,39,#selector(end),0x754754)
        message=label("检测只读取画面。开始后会消耗矿石和游戏金币。\n完成后自动返回游戏省电冒险。",24,44,382,54,13,secondary)
        message.maximumNumberOfLines=3
        message.lineBreakMode = .byWordWrapping
        message.cell?.wraps=true
        label("不要最小化游戏    ·    鼠标移至主屏左上角可中止",24,13,388,21,12,secondary)
        if let r=NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(CGPoint(x:r.maxX-451,y:r.midY+309))
        } else {panel.center()}
        refresh()
    }
    func controlTextDidChange(_ obj:Notification){refresh()}
    @objc func adjust(_ b:NSButton) {
        let n=goal?.ore ?? 5000
        oreField.stringValue=String(max(500,min(Budget.maxOre,n+b.tag)))
        refresh()
    }
    @objc func switchRun(_ b:NSButton) {
        modeIndex=b.tag
        notice(modeIndex==1 ? "循环会反复消耗矿石和游戏金币，直到点「停止」。\n每轮完成后自动回到游戏省电冒险。" : "执行一轮后自动停止，游戏继续省电冒险。")
    }
    @objc func preset(_ b:NSButton) {oreField.stringValue=String(b.tag);refresh()}
    @objc func refresh(){
        let busy=isActive || checking
        for c in configurable {c.isEnabled = !busy}
        inspect.isEnabled = !busy
        stop.isEnabled=isActive
        go.isEnabled = !busy && goal != nil
        for c in [go!,inspect!,stop!] {c.alphaValue=c.isEnabled ? 1 : 0.48}
        let continuous=modeIndex==1
        for b in choices {
            let on=b.tag==modeIndex
            b.layer?.backgroundColor=NSColor(gameRGB:on ? 0x455E84 : 0x323F59).cgColor
            b.layer?.borderWidth=on ? 1 : 0
            b.layer?.borderColor=NSColor(gameRGB:0x80C8D6).cgColor
            b.setAccessibilityValue(on ? "已选中" : "未选中")
        }
        for b in presets {
            let matching=b.tag==goal?.ore
            b.layer?.backgroundColor=NSColor(gameRGB:matching ? 0x46677C : 0x3B4A67).cgColor
            b.layer?.borderWidth=matching ? 1 : 0
            b.layer?.borderColor=tint.cgColor
        }
        go.title=isActive ? "运行中" : (continuous ? "开始循环" : "开始一轮")
        capText.stringValue=stepper.integerValue==0 ? "只打造" : "\(stepper.integerValue) 次"
        guard let plan=goal else {
            calc.stringValue="请检查数量"
            next.stringValue="请输入 500 到 99,500 之间的 500 的整数倍。"
            next.textColor=accent
            left.stringValue="等待有效门槛"
            gauge.value=0
            return
        }
        calc.stringValue="\(plan.weapons) 把"
        next.textColor=secondary
        next.stringValue="每把 500 矿石    ·    "+plan.batches
        qty.stringValue=seen.map{String($0)} ?? "—"
        if let ore=seen {
            let missing=max(0,plan.ore-ore)
            left.stringValue=missing==0 ? "已达目标" : "还差 \(missing) 矿石"
            gauge.value=CGFloat(ore)/CGFloat(plan.ore)
        } else {left.stringValue="点击「检测」读取";gauge.value=0}
    }
    func notice(_ s:String) {
        message.stringValue=s
        message.toolTip=s
        if let m=s.range(of:#"(?:矿石 |剩余 )[0-9]+"#,options:.regularExpression),
           let n=Int(s[m].filter{$0.isNumber}) {
            seen=n
        }
        refresh()
    }
    @objc func end(){
        task?.cancel()
        status.stringValue="●  正在停止"
        notice("已请求停止，正在取消后续操作。")
    }
    @objc func detect(){launch(check:true)}
    @objc func start(){launch(check:false)}
    func windowWillClose(_ notification:Notification){task?.cancel();NSApp.terminate(nil)}

    func launch(check:Bool) {
        guard task==nil,check || goal != nil else{return}
        let plan=goal ?? .standard
        let loop=modeIndex==1
        let cap=stepper.integerValue
        isActive = !check
        checking=check
        status.textColor=tint
        status.stringValue=check ? "●  检测中" : "●  运行中"
        notice(check ? "正在读取游戏窗口，不会点击。" : "请切到游戏的冒险页或省电页。切换页面时请暂时不要移动鼠标。")
        task=Task { @MainActor in
            defer { isActive=false;checking=false;task=nil;refresh() }
            do {
                let fd=try lockFile()
                defer {close(fd)}
                try screenPermission(prompt:true)
                try Task.checkCancellation()
                if check {
                    let c=try await Capture.take()
                    try Task.checkCancellation()
                    seen=c.view.ore
                    let v=c.view
                    let access=CGPreflightPostEventAccess()
                    status.stringValue=v.page == .unknown ? "●  请检查画面" : "●  已检测"
                    let hint=access ? (v.page == .sleep || v.page == .adventure ? "只读检测完成，未启动。" : "请从冒险页或省电页开始。") : "开始前请在「辅助功能」中允许终端。"
                    notice(v.text+"。"+hint)
                } else {
                    if !CGPreflightPostEventAccess() { _=CGRequestPostEventAccess() }
                    try Task.checkCancellation()
                    try await watch(loop:loop,cap:cap,plan:plan)
                    status.stringValue="●  已完成"
                    notice("本轮 \(plan.weapons) 把已完成，已回到游戏内省电冒险。")
                }
            } catch is CancellationError {
                status.stringValue="●  已停止"
                notice("已停止后续点击。如已进入结算页，请在游戏中确认结果。")
            } catch {
                status.stringValue="●  已停止"
                status.textColor=accent
                notice(String(describing:error))
            }
        }
    }
}
@MainActor enum PanelLink { static weak var current:GamePanel? }
@MainActor func showPanel() {
    let app=NSApplication.shared
    _=app.setActivationPolicy(.regular)
    let main=NSMenu()
    let file=NSMenuItem()
    let actions=NSMenu()
    actions.addItem(withTitle:"退出兵器王者助手",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
    file.submenu=actions
    main.addItem(file)
    let edit=NSMenuItem(title:"编辑",action:nil,keyEquivalent:"")
    let items=NSMenu(title:"编辑")
    items.addItem(withTitle:"剪切",action:#selector(NSText.cut(_:)),keyEquivalent:"x")
    items.addItem(withTitle:"复制",action:#selector(NSText.copy(_:)),keyEquivalent:"c")
    items.addItem(withTitle:"粘贴",action:#selector(NSText.paste(_:)),keyEquivalent:"v")
    items.addItem(withTitle:"全选",action:#selector(NSText.selectAll(_:)),keyEquivalent:"a")
    edit.submenu=items
    main.addItem(edit)
    app.mainMenu=main
    let p=GamePanel()
    PanelLink.current=p
    p.build()
    p.panel.makeKeyAndOrderFront(nil)
    p.panel.makeFirstResponder(nil)
    app.activate()
    withExtendedLifetime(p) {app.run()}
}
func lockFile() throws -> Int32 {
    let fd=open(CommandLine.arguments[0],O_RDONLY)
    guard fd>=0 else {throw Halt("无法锁定脚本文件")}
    guard flock(fd, LOCK_NB | LOCK_EX)==0 else {
        close(fd)
        throw Halt("另一个窗口正在检测或运行。请先在原窗口停止任务。")
    }
    return fd
}
func screenPermission(prompt:Bool) throws {
    guard CGPreflightScreenCaptureAccess() || (prompt && CGRequestScreenCaptureAccess()) else {
        throw Halt("请到「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」允许终端，重开终端后再试。")
    }
}
let help="""
兵器王者 · 双击打开面板，默认待机。每把 500 矿石。
--check 只读检测   --image 路径 离线读图   --self-test 离线自检
--once 执行一轮   --loop 持续运行（两者都会实际消耗游戏资源）
命令行默认为 5000 矿石一次打造 10 把，最多升级一次，攻击优先，完成后返回游戏省电冒险。
"""
@MainActor func run() async throws {
    let args=Array(CommandLine.arguments.dropFirst())
    let mode=args.first ?? "--help"
    if mode=="--self-test" {try await selfTest();return}
    if mode=="--image" {
        guard args.count>1 else{throw Halt("请提供本地截图路径。")}
        for file in args.dropFirst() {
            let img=try offline(file)
            let v=img.evaluate()
            say(v.text)
            if v.page == .unknown {
                say(img.blankOnResult()==nil ? "没有可确认的结算提示" : "已识别结算页")
            }
        }
        return
    }
    if mode=="--help" {say(help);return}
    guard ["--once","--loop","--check"].contains(mode),args.count==1 else{throw Halt(help)}
    let fd=try lockFile()
    defer {close(fd)}
    _ = NSApplication.shared.setActivationPolicy(.prohibited)
    try screenPermission(prompt:false)
    if mode=="--check" {
        let c=try await Capture.take()
        say("只读检测 · "+c.view.text)
        if !CGPreflightPostEventAccess() {say("自动点击前需在辅助功能中允许「终端」。")}
        say("未发送点击，未启动循环。")
        return
    }
    try await watch(loop:mode=="--loop",cap:1,plan:.standard)
}
if CommandLine.arguments.count==1 || Array(CommandLine.arguments.dropFirst())==["--panel"] {
    showPanel()
} else {
    do {try await run()} catch {
        say("停止 · "+String(describing:error))
        exit(1)
    }
}
