import SwiftUI

struct QuotaControls: View {
    @Binding var outside: Bool
    @Binding var inside: Bool
    @Binding var desktop: Bool
    @Binding var split: Bool
    @Binding var color: String
    var island: Binding<Bool>? = nil
    var unavailable = false
    @State private var expanded: String?

    var body: some View {
        VStack(alignment:.leading, spacing:9) {
            Text("额度显示").font(.headline).padding(.bottom,3)
            if let island {
                row("顶部灵动岛","关闭后，点菜单栏的圆环可以恢复灵动岛。") {
                    Toggle("顶部灵动岛",isOn:island).labelsHidden()
                }
            }
            row("左侧独立额度环","显示在灵动岛左边。点小圈可以直接切换双圈样式。") {
                Toggle("左侧独立额度环",isOn:$outside).labelsHidden().disabled(unavailable)
            }
            row("岛内额度环","在收起的灵动岛内显示额度，可以和左侧小圈同时开启。") {
                Toggle("岛内额度环",isOn:$inside).labelsHidden().disabled(island?.wrappedValue == false)
            }
            row("桌面额度卡片","在桌面单独显示。拖动卡片移动位置，拖右下角调整大小。") {
                Toggle("桌面额度卡片",isOn:$desktop).labelsHidden().disabled(unavailable)
            }
            Divider().padding(.vertical,2)
            row("双圈样式","数字是剩余百分比。只有周额度时显示单圈。",diagram:true) {
                Picker("双圈样式",selection:$split) {
                    Text("同心").tag(false)
                    Text("并排").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width:122)
            }
            row("圆环颜色",island == nil ? "同时改变左侧和岛内的额度环颜色。桌面卡片颜色单独设置。" : "左侧、岛内和桌面卡片共用这个颜色。") {
                HStack(spacing:3) {
                    ForEach(["mint","sky","amber","rose","white"],id:\.self){ key in
                        Button{color=key}label:{
                            Circle().fill(["mint":Color.mint,"sky":.cyan,"amber":.orange,"rose":.pink][key] ?? .primary)
                              .frame(width:16,height:16).padding(3)
                              .overlay(Circle().stroke(Color.primary.opacity(color==key ? 0.8:0),lineWidth:1.5))
                        }.buttonStyle(.plain).accessibilityLabel(["mint":"薄荷","sky":"天蓝","amber":"琥珀","rose":"玫瑰"][key] ?? "黑白")

                    }
                }
            }
        }.toggleStyle(.switch).controlSize(.small).font(.system(size:13))
    }

    private func row<C:View>(_ title:String,_ message:String,diagram:Bool=false,@ViewBuilder control:()->C)->some View {
        let active=expanded == title
        return VStack(alignment:.leading,spacing:5) {
            HStack(spacing:7) {
                Text(title).fixedSize()
                Spacer(minLength:0)
                control()
                Button { expanded = active ? nil:title } label: {
                    Image(systemName:active ? "questionmark.circle.fill":"questionmark.circle")
                        .font(.system(size:15)).foregroundStyle(active ? Color.accentColor:Color.secondary)
                        .frame(width:24,height:24).contentShape(Rectangle())
                }.buttonStyle(.plain).help(message)
                    .accessibilityLabel((active ? "收起":"查看")+title+"说明")
            }
            if active {
                VStack(alignment:.leading,spacing:7) {
                    if diagram {
                        HStack(spacing:8) {
                            ZStack {arc(22,0.72,.accentColor);arc(14,0.44,.secondary)}.frame(width:40)
                            Text("外圈和数字是每周，内圈是 5 小时")
                        }
                        HStack(spacing:8) {
                            HStack(spacing:4){arc(16,0.44,.secondary);arc(16,0.72,.accentColor)}.frame(width:40)
                            Text("左边是 5 小时，右边是每周")
                        }
                    }
                    Text(message).foregroundStyle(.secondary)
                }.font(.system(size:12)).fixedSize(horizontal:false,vertical:true)
                    .frame(maxWidth:.infinity,alignment:.leading).padding(9)
                    .background(Color.secondary.opacity(0.08),in:RoundedRectangle(cornerRadius:8))
            }
        }
    }

    private func arc(_ size:CGFloat,_ amount:CGFloat,_ color:Color)->some View {
        Circle().stroke(Color.secondary.opacity(0.23),lineWidth:2)
            .overlay(Circle().trim(from:0,to:amount).stroke(color,style:StrokeStyle(lineWidth:2,lineCap:.round)))
            .rotationEffect(.degrees(-90)).frame(width:size,height:size).accessibilityHidden(true)
    }
}
