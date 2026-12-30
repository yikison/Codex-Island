import AppKit
import SwiftUI

struct SavedIslandLayout:Codable,Equatable {
    var width:Double=580
    var height:Double=Double(IslandGeometry.minimumSize.height)
    var sidebar:Double=148
    var sidebarHidden:Bool?
    var docked=true
    var x:Double?
    var y:Double?
}

final class IslandLayout:ObservableObject {
    static let key="islandWindowLayout.v1"
    @Published var saved:SavedIslandLayout
    @Published var interacting=false
    @Published var snapReady=false
    private let defaults:UserDefaults?
    init(defaults:UserDefaults? = .standard) {
        self.defaults=defaults
        // Saved dimensions may come from a smaller or larger display.
        // Placement applies the current display bounds when the window opens.
        if let data=defaults?.data(forKey:Self.key),let value=try? JSONDecoder().decode(SavedIslandLayout.self,from:data),
           value.width.isFinite,value.height.isFinite,value.sidebar.isFinite,
           value.width>0,value.height>0,
           value.x.map({($0+value.width).isFinite}) != false,
           value.y.map({($0+value.height).isFinite}) != false {
            saved=value
        } else {saved=SavedIslandLayout()}
    }
    var size:NSSize{NSSize(width:saved.width,height:saved.height)}
    func sidebarWidth(in width:CGFloat)->CGFloat {IslandGeometry.sidebar(saved.sidebar,in:width)}
    var showsSidebar:Bool {saved.sidebarHidden != true}
    func toggleSidebar(){saved.sidebarHidden=showsSidebar;persist()}
    func remember(frame:NSRect) {
        var next=saved
        next.width=frame.width;next.height=frame.height
        next.x=frame.minX;next.y=frame.minY
        guard next != saved else{return}
        saved=next
        persist()
    }
    func persist(){if let data=try? JSONEncoder().encode(saved){defaults?.set(data,forKey:Self.key)}}
}

enum IslandGeometry {
    static let minimumSize=NSSize(width:480,height:480)
    static let minimumRestoredHeight:CGFloat=360
    static func sidebar(_ proposed:CGFloat,in width:CGFloat)->CGFloat {
        max(128,min(proposed,min(360,min(width*0.48,width-321))))
    }
    static func fitted(_ size:NSSize,in area:NSRect)->NSSize {
        NSSize(width:min(area.width,max(minimumSize.width,size.width)),height:min(area.height,max(minimumRestoredHeight,size.height)))
    }
    static func clamped(_ frame:NSRect,in area:NSRect)->NSRect {
        let size=fitted(frame.size,in:area)
        return NSRect(x:max(area.minX,min(frame.minX,area.maxX-size.width)),
                      y:max(area.minY,min(frame.minY,area.maxY-size.height)),width:size.width,height:size.height)
    }
    static func docked(size:NSSize,badge:NSRect,in area:NSRect)->NSRect {
        let size=fitted(size,in:area)
        return NSRect(x:max(area.minX,min((badge.midX-size.width/2).rounded(),area.maxX-size.width)),y:area.maxY-size.height,width:size.width,height:size.height)
    }
    static func resized(_ original:NSRect,delta:NSSize,in area:NSRect)->NSRect {
        // Dragging the lower-right corner keeps the upper-left corner fixed.
        func dimension(_ start:CGFloat,_ change:CGFloat,_ minimum:CGFloat,_ room:CGFloat)->CGFloat {
            if change==0 {return min(start,max(0,room))}
            // A shorter restored window can grow continuously from its saved size.
            // AppKit uses integral window sizes, so round before setting the frame.
            let lowerBound=min(start,minimum)
            let upperBound=max(0,room.rounded(.down))
            return min(upperBound,max(lowerBound,(start+change).rounded()))
        }
        let width=dimension(original.width,delta.width,minimumSize.width,area.maxX-original.minX)
        let height=dimension(original.height,-delta.height,minimumSize.height,original.maxY-area.minY)
        return NSRect(x:original.minX,y:original.maxY-height,width:width,height:height)
    }
    static func shouldSnap(_ frame:NSRect,to dock:NSRect)->Bool {
        abs(frame.maxY-dock.maxY)<=32 && abs(frame.minX-dock.minX)<=96
    }
    // A pointer pinned to the screen top reaches maxY. Keep maxX exclusive for
    // the adjacent menu-bar item and use the same edge for hover and clicks.
    static func compactContains(_ point:NSPoint,in rect:NSRect)->Bool {
        !rect.isEmpty && point.x>=rect.minX && point.x<rect.maxX && point.y>=rect.minY && point.y<=rect.maxY
    }
    static func shouldCollapseOnClick(mouse:NSPoint,window:NSRect,hover:NSRect,interacting:Bool)->Bool {
        !interacting && !window.contains(mouse) && !compactContains(mouse,in:hover)
    }
    static func keepsOpen(mouse:NSPoint,window:NSRect,badge:NSRect,margin:CGFloat)->Bool {
        let bridge=NSRect(x:badge.minX,y:window.maxY,width:badge.width,height:max(0,badge.minY-window.maxY))
        return window.insetBy(dx:-margin,dy:-margin).contains(mouse) || badge.contains(mouse) || bridge.contains(mouse)
    }
}

enum IslandDragKind {case move,resize,divider}
enum IslandDragPhase {case began,changed,ended}
typealias IslandDragAction=(IslandDragKind,IslandDragPhase,NSSize)->Void

// Native mouse events also receive macOS's existing three-finger drag gesture.
// Capture continues outside the hit area until mouse-up, so a quick drag cannot
// accidentally collapse the panel or lose the end of a resize.
final class IslandDragView:NSView {
    var kind:IslandDragKind = .move
    var action:IslandDragAction={_,_,_ in}
    private var start:NSPoint?
    private weak var dragWindow:NSWindow?
    override var acceptsFirstResponder:Bool{false}
    override func acceptsFirstMouse(for event:NSEvent?)->Bool{true}
    override var mouseDownCanMoveWindow:Bool{false}
    var cursor:NSCursor {
        switch kind {
        case .move:return .openHand
        case .divider:return .resizeLeftRight
        case .resize:
            if #available(macOS 15.0,*) {return .frameResize(position:.bottomRight,directions:.all)}
            return Self.diagonalCursor
        }
    }
    private static let diagonalCursor:NSCursor = {
        let image=NSImage(size:NSSize(width:20,height:20),flipped:false){_ in
            let p=NSBezierPath();p.move(to:NSPoint(x:4,y:16));p.line(to:NSPoint(x:16,y:4))
            p.move(to:NSPoint(x:4,y:10));p.line(to:NSPoint(x:4,y:16));p.line(to:NSPoint(x:10,y:16))
            p.move(to:NSPoint(x:10,y:4));p.line(to:NSPoint(x:16,y:4));p.line(to:NSPoint(x:16,y:10))
            p.lineWidth=3;NSColor.white.setStroke();p.stroke()
            p.lineWidth=1.5;NSColor.black.setStroke();p.stroke();return true
        }
        return NSCursor(image:image,hotSpot:NSPoint(x:10,y:10))
    }()
    override func resetCursorRects(){addCursorRect(bounds,cursor:cursor)}
    private func point(_ event:NSEvent)->NSPoint {(window ?? dragWindow ?? event.window)?.convertPoint(toScreen:event.locationInWindow) ?? event.locationInWindow}
    override func mouseDown(with event:NSEvent){
        guard event.buttonNumber==0 else{return}
        dragWindow=window;start=point(event);action(kind,.began,.zero)
        if kind == .move {NSCursor.closedHand.set()}
    }
    override func mouseDragged(with event:NSEvent){
        guard let start=start else{return};let p=point(event)
        action(kind,.changed,NSSize(width:p.x-start.x,height:p.y-start.y))
    }
    override func mouseUp(with event:NSEvent){
        guard let start=start else{return};let p=point(event)
        self.start=nil;action(kind,.ended,NSSize(width:p.x-start.x,height:p.y-start.y));dragWindow=nil;cursor.set()
    }
    override func draw(_ dirtyRect:NSRect){
        guard kind == .resize else{return}
        NSColor(white:0.62,alpha:1).setStroke()
        for offset:CGFloat in [0,4] {
            let path=NSBezierPath();path.lineWidth=1.2;path.lineCapStyle = .round
            path.move(to:NSPoint(x:bounds.maxX-8-offset,y:7))
            path.line(to:NSPoint(x:bounds.maxX-7,y:8+offset));path.stroke()
        }
    }
}

struct IslandDragRegion:NSViewRepresentable {
    var kind:IslandDragKind
    var action:IslandDragAction
    func makeNSView(context:Context)->IslandDragView {
        let view=IslandDragView();configure(view);return view
    }
    func updateNSView(_ view:IslandDragView,context:Context){configure(view)}
    private func configure(_ view:IslandDragView){
        view.kind=kind;view.action=action
        let label:String
        switch kind {
        case .move:label="拖动顶栏移动窗口，靠近灵动岛松手吸附"
        case .resize:label="拖动右下角调整大小，尺寸自动保存"
        case .divider:label="左右拖动调整聊天列表宽度"
        }
        view.toolTip=label;view.setAccessibilityLabel(label)
    }
}

struct WorkspaceLayoutPlan {
    let sidebar:CGFloat
    let mainWidth:CGFloat
    let mainHeight:CGFloat
    let workWidth:CGFloat
    let workHeight:CGFloat
    let stacked:Bool

    init(width:CGFloat,height:CGFloat,preferredSidebar:CGFloat,preferredWorkspace:CGFloat,workspace:Bool) {
        let contentHeight=max(1,height-35)
        sidebar=workspace && width-preferredSidebar<638 ? 0:preferredSidebar
        let area=max(1,width-sidebar)
        stacked=workspace && area<638
        if stacked {
            // Smaller displays can leave less than the two pane minima combined.
            mainHeight=contentHeight<315 ? contentHeight*(180.0/315.0)
                : min(contentHeight-135,max(180,contentHeight*0.57))
            workHeight=contentHeight-mainHeight
            mainWidth=area;workWidth=area
        } else {
            workWidth=workspace ? min(area-328,max(288,preferredWorkspace)):0
            mainWidth=area-workWidth;mainHeight=contentHeight;workHeight=contentHeight
        }
    }
}
