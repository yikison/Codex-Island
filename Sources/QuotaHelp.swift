import SwiftUI

struct QuotaControls: View {
    @Binding var outside: Bool
    @Binding var inside: Bool
    @Binding var desktop: Bool
    @Binding var split: Bool
    @Binding var color: String
    var island: Binding<Bool>? = nil
    var unavailable = false
    @AppStorage("islandContinuousWorkingAnimation") private var continuousWorkingAnimation=false

    var body: some View {
        VStack(alignment:.leading, spacing:12) {
            Text("自定义额度环").font(.headline).padding(.bottom,3)
            if let island {
                row("顶部灵动岛","关闭后点菜单栏圆环恢复") {
                    Toggle("顶部灵动岛",isOn:island).labelsHidden()
                }
            }
            row("左侧独立额度环","点圆环看剩余与重置时间") {
                Toggle("左侧独立额度环",isOn:$outside).labelsHidden().disabled(unavailable)
            }
            row("岛内额度环","收起时显示在岛内") {
                Toggle("岛内额度环",isOn:$inside).labelsHidden().disabled(island?.wrappedValue == false)
            }

            row("工作时持续动画","默认关闭省电；悬停和点招呼仍有动画") {
                Toggle("工作时持续动画",isOn:$continuousWorkingAnimation).labelsHidden()
            }
            row("桌面额度卡片","拖动右下角调整大小") {
                Toggle("桌面额度卡片",isOn:$desktop).labelsHidden().disabled(unavailable)
            }
            Divider().padding(.vertical,2)
            row("双圈样式",split ? "左 5 小时 · 右每周":"内 5 小时 · 外每周",diagram:true) {
                Picker("双圈样式",selection:$split) {
                    Text("同心").tag(false)
                    Text("并排").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width:122)
            }
            Text("数字是剩余百分比。只有周额度时显示单圈。")
                .font(.system(size:12)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            row("圆环颜色",island == nil ? "左侧和岛内同步换色" : "三个位置同步换色") {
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
        HStack(spacing:12) {
            HStack(spacing:4) {
                Text(title).fixedSize()
                Spacer(minLength:0)
                control()
            }.frame(width:188)
            HStack(spacing:6) {
                if diagram {
                    if split {
                        HStack(spacing:3) {arc(14,0.44,.secondary);arc(14,0.72,.accentColor)}
                    } else {
                        ZStack {arc(21,0.72,.accentColor);arc(13,0.44,.secondary)}.frame(width:31)
                    }
                }
                Text(message).font(.system(size:12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }.frame(maxWidth:.infinity,alignment:.leading)
        }.frame(minHeight:24)
    }

    private func arc(_ size:CGFloat,_ amount:CGFloat,_ color:Color)->some View {
        Circle().stroke(Color.secondary.opacity(0.23),lineWidth:2)
            .overlay(Circle().trim(from:0,to:amount).stroke(color,style:StrokeStyle(lineWidth:2,lineCap:.round)))
            .rotationEffect(.degrees(-90)).frame(width:size,height:size).accessibilityHidden(true)
    }
}
