import AppKit
import Darwin
import SwiftUI
import IslandTerminalKit

final class WorkspaceTerminal:ObservableObject,LocalProcessDelegate,TerminalViewDelegate {
    let view=IslandTerminalView(frame:NSRect(x:0,y:0,width:320,height:160))
    @Published private(set) var running=false
    @Published private(set) var status="终端未启动"
    private var process:LocalProcess?

    init(){view.terminalDelegate=self}

    static func environment(home:String,user:String)->[String] {
        ["TERM=xterm-256color","LANG=en_US.UTF-8","PATH=/usr/bin:/bin:/usr/sbin:/sbin",
         "HOME="+home,"USER="+user,"LOGNAME="+user,"HISTFILE=/dev/null","PS1=island $ "]
    }

    func start(in directory:URL?) {
        guard !running else{return}
        guard let directory, (try? directory.resourceValues(forKeys:[.isDirectoryKey]).isDirectory)==true else {
            status="没有可用的本机工作目录";return
        }
        startProcess("/bin/bash",args:["--noprofile","--norc","+m","-i"],in:directory)
        if running {view.window?.makeFirstResponder(view)}
    }

    private func startProcess(_ executable:String,args:[String],in directory:URL) {
        let task=LocalProcess(delegate:self)
        process=task
        task.startProcess(executable:executable,args:args,
                          environment:Self.environment(home:FileManager.default.homeDirectoryForCurrentUser.path,user:NSUserName()),
                          currentDirectory:directory.path)
        running=task.running
        status=running ? "运行中":"无法启动本机终端"
    }

    func close() {
        guard let task=process,task.running,task.shellPid>1 else{return}
        let pid=task.shellPid
        let pgid=task.childfd>=0 ? tcgetpgrp(task.childfd):-1
        // The shell has job control disabled, so ordinary descendants share
        // its owned process group. Signal while the leader is still ours.
        if pgid>1,pgid != pid,getsid(pgid)==pid {kill(-pgid,SIGKILL)}
        if getsid(pid)==pid {kill(-pid,SIGKILL)}
        else {kill(pid,SIGKILL)}
        status="正在关闭"
        // Keep SwiftTerm's exit monitor alive if the tab was just removed.
        DispatchQueue.main.asyncAfter(deadline:.now()+0.8){[self] in withExtendedLifetime(self){}}

    }

    func processTerminated(_ source:LocalProcess,exitCode:Int32?) {
        guard process===source else{return}
        running=false
        if let exitCode {
            status = exitCode & 0x7f == 0 ? "已退出（\(exitCode >> 8 & 0xff)）" : "已停止（信号 \(exitCode & 0x7f)）"
        } else {status="终端已关闭"}
    }

    func dataReceived(slice:ArraySlice<UInt8>){view.feed(byteArray:slice)}
    func getWindowSize()->winsize {
        let grid=view.getTerminal()
        return winsize(ws_row:UInt16(clamping:grid.rows),ws_col:UInt16(clamping:grid.cols),ws_xpixel:0,ws_ypixel:0)
    }
    func sizeChanged(source:TerminalView,newCols:Int,newRows:Int) {
        guard let process,process.running,process.childfd>=0 else{return}
        var size=getWindowSize()
        _=PseudoTerminalHelpers.setWinSize(masterPtyDescriptor:process.childfd,windowSize:&size)
    }
    func setTerminalTitle(source:TerminalView,title:String){}
    func hostCurrentDirectoryUpdate(source:TerminalView,directory:String?){}
    func send(source:TerminalView,data:ArraySlice<UInt8>){if source===view {process?.send(data:data)}}
    func scrolled(source:TerminalView,position:Double){}
    func requestOpenLink(source:TerminalView,link:String,params:[String:String]){}
    func bell(source:TerminalView){}
    func clipboardCopy(source:TerminalView,content:Data){}
    func clipboardRead(source:TerminalView)->Data? {nil}
    func iTermContent(source:TerminalView,content:ArraySlice<UInt8>){}
    func rangeChanged(source:TerminalView,startY:Int,endY:Int){}

    #if CODEX_ISLAND_CHECKS
    var childPID:Int32? {process?.shellPid}
    func startFixture(_ executable:String,args:[String],in directory:URL) {
        startProcess(executable,args:args,in:directory)
    }
    #endif
}

final class IslandTerminalView:TerminalView {
    override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
}

struct WorkspaceTerminalPane:View {
    @ObservedObject var terminal:WorkspaceTerminal
    let directory:URL?
    var body:some View {
        VStack(spacing:0) {
            HStack {
                VStack(alignment:.leading,spacing:2) {
                    Text(terminal.status).fontWeight(.medium)
                    Text(directory?.path ?? "无本机工作目录").lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(ChatAppearance.secondaryInk)
                }
                Spacer()
                if !terminal.running {
                    Button("启动终端"){terminal.start(in:directory)}.disabled(directory==nil)
                }
            }.font(.system(size:11)).padding(8)
            Divider()
            WorkspaceTerminalHost(view:terminal.view)
        }
    }
}

private struct WorkspaceTerminalHost:NSViewRepresentable {
    let view:IslandTerminalView
    func makeNSView(context:Context)->IslandTerminalView {view}
    func updateNSView(_ view:IslandTerminalView,context:Context) {
        view.nativeForegroundColor=NSColor.textColor
        view.nativeBackgroundColor=NSColor.textBackgroundColor
    }
}
