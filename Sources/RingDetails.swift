import SwiftUI

enum RingResetCountdown {
    static func fraction(_ window:IslandQuotaWindow,at date:Date)->Double? {
        guard let remaining=window.timeFraction(at:date),remaining.isFinite else{return nil}
        return max(0,min(1,remaining))
    }
    static func label(_ window:IslandQuotaWindow,at date:Date)->String {
        guard let reset=window.resetsAt,reset.isFinite else{return "待更新"}
        let remaining=reset-date.timeIntervalSince1970
        guard remaining.isFinite,remaining<315360000 else{return "待更新"}
        guard remaining>0 else{return "等待额度更新"}
        guard remaining>=60 else{return "不足1分钟"}
        let total=Int(remaining/60),days=total/1440,hours=(total%1440)/60,mins=total%60
        if days>0 {return "\(days)天 \(hours)小时 \(mins)分"}
        if hours>0 {return "\(hours)小时 \(mins)分"}
        return "\(mins)分钟"
    }
}

struct RingDetails:View {
    @ObservedObject var store:IslandStore
    var close:()->Void
    @AppStorage("islandQuotaColor") private var palette="mint"
    @AppStorage("islandQuotaSplit") private var split=false
    private let colors:[(String,Color,String)]=[("mint",.mint,"薄荷绿"),("sky",.cyan,"天蓝"),("amber",.yellow,"琥珀黄"),("rose",.pink,"玫瑰红"),("white",.white,"白色")]
    var body:some View {
        let windows=store.quota?.bucket.windows ?? []
        let tint=colors.first{$0.0==palette}?.1 ?? .mint
        VStack(spacing:12){
            HStack {
                Text("Codex 额度").font(.headline)
                Spacer()
                if store.readingQuota {ProgressView().controlSize(.small)}
                else {Button {store.refreshQuota(force:true)} label:{Image(systemName:"arrow.clockwise").frame(width:24,height:24)}.help("刷新额度")}
                Button(action:close){Image(systemName:"xmark").frame(width:24,height:24)}.help("关闭")
            }
            TimelineView(.periodic(from:.now,by:15)){ context in
                VStack(spacing:10){
                    if windows.isEmpty {Text(store.quotaError.isEmpty ? "正在读取额度…":"额度暂不可用，请刷新").foregroundStyle(.secondary)}
                    ForEach(windows.indices,id:\.self){ i in
                        let w=windows[i]
                        let age=context.date.timeIntervalSince(store.quota?.fetchedAt ?? .distantPast)
                        let value=(0...180).contains(age) && !w.expired(at:context.date) ? w.remaining:nil
                        VStack(spacing:5){
                            HStack(alignment:.firstTextBaseline){
                                Text(w.label).fontWeight(.medium)
                                Spacer()
                                Text(value.map{"剩余 \($0)%"} ?? "待更新").font(.system(size:16,weight:.semibold)).monospacedDigit()
                            }
                            if let value {
                                GeometryReader { geo in
                                    Capsule().fill(Color.white.opacity(0.15))
                                        .overlay(alignment:.leading){
                                            Capsule().fill(tint).frame(width:geo.size.width*CGFloat(value)/100)
                                        }
                                }.frame(height:6).padding(.vertical,3)
                                Text(IslandQuotaSnapshot.resetText(w)).font(.caption).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading)
                                HStack(alignment:.firstTextBaseline) {
                                    Text("剩余时间").fontWeight(.medium)
                                    Spacer()
                                    Text(RingResetCountdown.label(w,at:context.date))
                                        .font(.system(size:14,weight:.semibold)).monospacedDigit()
                                }.padding(.top,3)
                                if let fraction=RingResetCountdown.fraction(w,at:context.date) {
                                    GeometryReader { geo in
                                        Capsule().fill(Color.white.opacity(0.15))
                                            .overlay(alignment:.leading){
                                                Capsule().fill(tint).frame(width:geo.size.width*CGFloat(fraction))
                                            }
                                    }.frame(height:6).padding(.vertical,3)
                                }
                            }
                        }
                    }
                }
            }
            Divider()
            HStack {
                Text("圆环颜色")
                Spacer()
                ForEach(colors.indices,id:\.self){i in
                    let choice=colors[i]
                    Button{palette=choice.0} label:{
                        Circle().fill(choice.1).frame(width:15,height:15)
                            .overlay{if palette==choice.0 {Image(systemName:"checkmark").font(.system(size:9,weight:.bold)).foregroundStyle(.black)}}
                            .frame(width:21,height:24).contentShape(Rectangle())
                    }.help(choice.2).accessibilityLabel(choice.2).accessibilityValue(palette==choice.0 ? "已选":"")
                }
            }
            if windows.count==2 {
                Picker("双圈样式",selection:$split){Text("同心").tag(false);Text("并排").tag(true)}.pickerStyle(.segmented)
            }
        }.buttonStyle(.plain).padding(14).frame(width:256)
        .background(.regularMaterial,in:RoundedRectangle(cornerRadius:16,style:.continuous))
        .environment(\.colorScheme,.dark)
    }
}
