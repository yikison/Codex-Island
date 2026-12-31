import SwiftUI

struct QuotaHelpHeader: View {
    @State private var expanded=false
    var body:some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Text("额度显示").font(.headline)
                Spacer()
                Button {expanded.toggle()} label:{
                    Image(systemName:expanded ? "questionmark.circle.fill":"questionmark.circle")
                        .font(.system(size:16)).frame(width:24,height:24).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(expanded ? "收起额度说明":"查看额度说明").help("怎么看额度环")
            }
            if expanded {
                HStack(spacing:10) {
                    ZStack { arc(24,0.72,.accentColor); arc(15,0.44,.secondary) }.frame(width:42)
                    Text("外圈和数字是每周\n内圈是 5 小时")
                }
                HStack(spacing:10) {
                    HStack(spacing:4) {arc(17,0.44,.secondary);arc(17,0.72,.accentColor)}.frame(width:42)
                    Text("左边是 5 小时\n右边是每周")
                }
                Text("数字是剩余百分比。只有周额度时显示单圈。").foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Divider()
            }
        }.font(.system(size:12))
    }
    private func arc(_ size:CGFloat,_ amount:CGFloat,_ color:Color)->some View {
        Circle().stroke(Color.secondary.opacity(0.23),lineWidth:2)
            .overlay(Circle().trim(from:0,to:amount).stroke(color,style:StrokeStyle(lineWidth:2,lineCap:.round)))
            .rotationEffect(.degrees(-90)).frame(width:size,height:size).accessibilityHidden(true)
    }
}
