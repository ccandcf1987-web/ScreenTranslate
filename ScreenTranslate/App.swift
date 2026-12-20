import SwiftUI
import Vision
import AVKit
import PhotosUI

@main struct ScreenTranslateApp: App { var body: some Scene { WindowGroup { ContentView() } } }

struct ContentView: View {
    @ObservedObject private var pip = PiP.shared
    @State private var item: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var original = ""
    @State private var translated = ""
    @State private var busy = false
    @State private var target = "zh-CN"
    let langs = [("中文","zh-CN"),("英文","en"),("日文","ja"),("韩文","ko")]
    var body: some View {
        NavigationStack {
            VStack(spacing:16) {
                if let image { Image(uiImage:image).resizable().scaledToFit().frame(maxHeight:260).cornerRadius(12) }
                PhotosPicker(selection:$item, matching:.images) {
                    Label("选截图翻译", systemImage:"photo.on.rectangle").font(.headline)
                        .frame(maxWidth:.infinity).padding().background(Color.blue).foregroundColor(.white).cornerRadius(12)
                }
                Picker("译成", selection:$target) { ForEach(langs,id:\.1){ Text($0.0).tag($0.1) } }.pickerStyle(.segmented)
                if busy { ProgressView("识别翻译中…") }
                if !original.isEmpty {
                    ScrollView { VStack(alignment:.leading,spacing:10){
                        Text("原文").font(.caption).foregroundColor(.secondary); Text(original)
                        Divider(); Text("译文").font(.caption).foregroundColor(.secondary)
                        Text(translated).font(.title3).bold()
                    }.frame(maxWidth:.infinity,alignment:.leading) }
                    Button { PiP.shared.show(text: translated.isEmpty ? original : translated) } label: {
                        Label("画中画悬浮显示", systemImage:"pip.enter").frame(maxWidth:.infinity).padding()
                            .background(Color.green).foregroundColor(.white).cornerRadius(12)
                    }
                }
                if !pip.status.isEmpty {
                    Text(pip.status).font(.footnote).foregroundColor(.orange)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }
                Spacer()
                Text("切到别的 App 后译文小窗会一直悬浮，可拖动缩放").font(.footnote).foregroundColor(.secondary)
            }.padding().navigationTitle("屏幕翻译")
            .onChange(of:item) { _ in Task { await load() } }
        }
    }
    func load() async {
        guard let data = try? await item?.loadTransferable(type:Data.self), let img = UIImage(data:data) else { return }
        image = img; busy = true; defer { busy = false }
        original = await OCR.recognize(img)
        translated = await Translator.translate(original, to: target)
    }
}

enum OCR {
    static func recognize(_ img: UIImage) async -> String {
        guard let cg = img.cgImage else { return "" }
        return await withCheckedContinuation { cont in
            let req = VNRecognizeTextRequest { r,_ in
                let lines = (r.results as? [VNRecognizedTextObservation] ?? [])
                    .sorted { $0.boundingBox.minY > $1.boundingBox.minY }
                    .compactMap { $0.topCandidates(1).first?.string }
                cont.resume(returning: lines.joined(separator:"\n"))
            }
            req.recognitionLevel = .accurate
            req.recognitionLanguages = ["zh-Hans","ja-JP","ko-KR","en-US"]
            try? VNImageRequestHandler(cgImage:cg).perform([req])
        }
    }
}

enum Translator {
    static func translate(_ text:String, to:String) async -> String {
        guard !text.isEmpty else { return "" }
        var comps = URLComponents(string:"https://translate.googleapis.com/translate_a/single")!
        comps.queryItems = [.init(name:"client",value:"gtx"),.init(name:"sl",value:"auto"),
                            .init(name:"tl",value:to),.init(name:"dt",value:"t"),.init(name:"q",value:text)]
        guard let url = comps.url, let (data,_) = try? await URLSession.shared.data(from:url),
              let arr = try? JSONSerialization.jsonObject(with:data) as? [Any],
              let segs = arr.first as? [Any] else { return "翻译失败，检查网络" }
        return segs.compactMap { ($0 as? [Any])?.first as? String }.joined()
    }
}

final class PiP: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    static let shared = PiP()
    @Published var status = ""
    private var controller: AVPictureInPictureController?
    private var player: AVPlayer?
    private var layer: AVPlayerLayer?
    private var observation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var started = false
    private func setStatus(_ s:String) { DispatchQueue.main.async { self.status = s } }
    func show(text:String) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            setStatus("这台设备不支持画中画"); return
        }
        setStatus("正在准备小窗…")
        started = false
        observation?.invalidate(); observation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        layer?.removeFromSuperlayer()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode:.moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let img = render(text:text)
        guard let url = makeVideo(image:img) else { setStatus("小窗视频生成失败"); return }
        player = AVPlayer(url:url)
        player?.actionAtItemEnd = .none
        endObserver = NotificationCenter.default.addObserver(forName:.AVPlayerItemDidPlayToEndTime, object:player?.currentItem, queue:.main) { [weak self] _ in
            self?.player?.seek(to:.zero); self?.player?.play()
        }
        let layer = AVPlayerLayer(player:player)
        layer.videoGravity = .resizeAspect
        self.layer = layer
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let win = scenes.flatMap({ $0.windows }).first(where:{ $0.isKeyWindow }) ?? scenes.first?.windows.first else {
            setStatus("没找到当前窗口"); return
        }
        let w = win.bounds.width - 40
        layer.frame = CGRect(x:20, y:win.bounds.height - w*9/16 - 60, width:w, height:w*9/16)
        layer.opacity = 1
        win.layer.addSublayer(layer)
        guard let c = AVPictureInPictureController(playerLayer:layer) else {
            setStatus("画中画控制器创建失败"); return
        }
        c.delegate = self
        c.canStartPictureInPictureAutomaticallyFromInline = true
        controller = c
        // 必须等系统说 isPictureInPicturePossible 才能启动，固定延时硬启动会被系统静默拒绝
        observation = c.observe(\.isPictureInPicturePossible, options:[.initial,.new]) { [weak self] ctrl,_ in
            guard let self, ctrl.isPictureInPicturePossible, !ctrl.isPictureInPictureActive, !self.started else { return }
            self.started = true
            DispatchQueue.main.async { ctrl.startPictureInPicture() }
        }
        player?.play()
        DispatchQueue.main.asyncAfter(deadline:.now()+4) { [weak self] in
            guard let self, let c = self.controller, !c.isPictureInPictureActive else { return }
            self.setStatus("小窗没启动（possible=\(c.isPictureInPicturePossible)），把这行截图发我")
        }
    }
    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        setStatus("小窗已启动，切到别的 App 就能看到译文悬浮")
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        setStatus("小窗启动失败：\(error.localizedDescription)")
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        layer?.removeFromSuperlayer(); layer = nil
        setStatus("")
    }
    func pictureInPictureController(_ c: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
    func render(text:String) -> UIImage {
        let size = CGSize(width:640,height:360)
        return UIGraphicsImageRenderer(size:size).image { ctx in
            UIColor(white:0.08,alpha:1).setFill(); ctx.fill(CGRect(origin:.zero,size:size))
            let attrs:[NSAttributedString.Key:Any] = [.font:UIFont.systemFont(ofSize:30,weight:.semibold),
                .foregroundColor:UIColor.white]
            (text as NSString).draw(in:CGRect(x:24,y:24,width:592,height:312), withAttributes:attrs)
        }
    }
    func makeVideo(image:UIImage) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pip.mp4")
        try? FileManager.default.removeItem(at:url)
        guard let writer = try? AVAssetWriter(outputURL:url, fileType:.mp4) else { return nil }
        let input = AVAssetWriterInput(mediaType:.video, outputSettings:[
            AVVideoCodecKey:AVVideoCodecType.h264, AVVideoWidthKey:640, AVVideoHeightKey:360])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input, sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String:640, kCVPixelBufferHeightKey as String:360])
        input.expectsMediaDataInRealTime = false
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime:.zero)
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
        guard let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        let ctx = CGContext(data:CVPixelBufferGetBaseAddress(buf), width:640, height:360,
            bitsPerComponent:8, bytesPerRow:CVPixelBufferGetBytesPerRow(buf),
            space:CGColorSpaceCreateDeviceRGB(), bitmapInfo:CGImageAlphaInfo.noneSkipFirst.rawValue)
        // 像素缓冲原点与图片相反，不翻转译文会上下颠倒
        ctx?.translateBy(x:0, y:360); ctx?.scaleBy(x:1, y:-1)
        if let cg = image.cgImage { ctx?.draw(cg, in:CGRect(x:0,y:0,width:640,height:360)) }
        CVPixelBufferUnlockBaseAddress(buf, [])
        for t in 0..<10 { while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval:0.05) }; adaptor.append(buf, withPresentationTime:CMTime(value:CMTimeValue(t), timescale:1)) }
        input.markAsFinished()
        let sem = DispatchSemaphore(value:0); writer.finishWriting { sem.signal() }; sem.wait()
        return url
    }
}
