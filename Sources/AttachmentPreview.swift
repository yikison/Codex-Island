import SwiftUI
import ImageIO

final class AttachmentPreviewLoader:ObservableObject {
    @Published var image:NSImage?
    @Published var failed=false
    private var token=UUID()
    static func read(_ path:String)->NSImage? {
        ImageThumbnailWorker.read(path,maximumPixel:4096)
    }
    func load(_ path:String){
        let next=UUID();token=next;image=nil;failed=false
        DispatchQueue.global(qos:.userInitiated).async{[weak self] in
            let image=Self.read(path)
            DispatchQueue.main.async{guard let self=self,self.token==next else{return};self.image=image;self.failed=image==nil}
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+3){[weak self] in
            guard let self=self,self.token==next,self.image==nil else{return}
            self.token=UUID();self.failed=true
        }
    }
}
struct AttachmentPreview:View {
    var attachment:ImageAttachment
    var close:()->Void
    var useInQuestion:(()->Void)?=nil
    @StateObject private var loader=AttachmentPreviewLoader()
    @State private var zoom:CGFloat=1
    var body:some View {
        VStack(spacing:0){
            HStack(spacing:12){
                Text(attachment.name).font(.system(size:11,weight:.medium)).lineLimit(1)
                Spacer(minLength:8)
                if let useInQuestion {
                    Button(action:useInQuestion) {
                        Text("引用到提问").font(.system(size:12,weight:.medium)).padding(.horizontal,7)
                            .frame(minHeight:28).contentShape(Rectangle())
                    }.disabled(loader.image==nil).accessibilityIdentifier("island-gpt-reference-image")
                }
                Button{zoom=max(1,zoom-0.5)} label:{Image(systemName:"minus.magnifyingglass")}.disabled(zoom<=1).help("缩小")
                Button(zoom==1 ? "适应窗口":"\(Int(zoom*100))%") {zoom=1}.font(.system(size:10)).help("适应窗口")
                Button{zoom=min(4,zoom+0.5)} label:{Image(systemName:"plus.magnifyingglass")}.disabled(zoom>=4).help("放大")
                Button(action:close){Image(systemName:"xmark")}.help("关闭预览，Esc 返回草稿").accessibilityIdentifier("island-close-image-preview")
            }.buttonStyle(.plain).padding(14)
            Divider()
            GeometryReader{area in
                if let image=loader.image {
                    ScrollView([.horizontal,.vertical]){
                        Image(nsImage:image).resizable().scaledToFit()
                            .frame(width:max(1,area.size.width-24)*zoom,height:max(1,area.size.height-24)*zoom).padding(12)
                    }.centerPreview().background(ChatAppearance.quietControl)
                } else {
                    Group{if loader.failed {Text("图片暂时无法读取").font(.system(size:12)).foregroundStyle(.secondary)} else {ProgressView().controlSize(.small)}}
                        .frame(maxWidth:.infinity,maxHeight:.infinity)
                }
            }
        }.background(ChatAppearance.canvas).clipShape(RoundedRectangle(cornerRadius:18)).overlay(RoundedRectangle(cornerRadius:18).stroke(ChatAppearance.cardBorder,lineWidth:0.7))
            .accessibilityIdentifier("island-image-preview")
            .onAppear{loader.load(attachment.path)}
    }
}

private extension View {
    @ViewBuilder func centerPreview() -> some View {
        if #available(macOS 14, *) { defaultScrollAnchor(.center) } else { self }
    }
}
