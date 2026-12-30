import AppKit
import SwiftUI
import WebKit

final class IslandWebPage:NSObject,ObservableObject,WKNavigationDelegate,WKUIDelegate {
    @Published var loading=false
    @Published var location:URL?
    @Published var canGoBack=false
    @Published var canGoForward=false
    @Published var error:String?
    private var currentNavigation:WKNavigation?
    private var stopped=false
    lazy var view:WKWebView = {
        let configuration=WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view=WKWebView(frame:.zero,configuration:configuration)
        view.navigationDelegate=self;view.uiDelegate=self
        return view
    }()

    static func address(_ text:String)->URL? {
        let trimmed=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !trimmed.isEmpty,trimmed.rangeOfCharacter(from:.whitespacesAndNewlines)==nil else{return nil}
        let raw=trimmed.contains("://") ? trimmed:"https://"+trimmed
        guard let url=URL(string:raw),allowed(url) else{return nil}
        return url
    }
    private static func allowed(_ url:URL)->Bool {
        guard let scheme=url.scheme?.lowercased(),["https","http"].contains(scheme),
              let host=url.host,!host.isEmpty else{return false}
        return url.user==nil && url.password==nil
    }
    func webView(_ webView:WKWebView,decidePolicyFor navigationAction:WKNavigationAction,decisionHandler:@escaping(WKNavigationActionPolicy)->Void) {
        guard let url=navigationAction.request.url,Self.allowed(url) else{
            if navigationAction.targetFrame?.isMainFrame==true {error="这个页面请求了受限地址。"}
            decisionHandler(.cancel);return
        }
        if navigationAction.targetFrame==nil {
            decisionHandler(.cancel)
            if navigationAction.navigationType == .linkActivated {webView.load(navigationAction.request)}
        } else {decisionHandler(.allow)}
    }
    func webView(_ webView:WKWebView,requestMediaCapturePermissionFor origin:WKSecurityOrigin,initiatedByFrame frame:WKFrameInfo,type:WKMediaCaptureType,decisionHandler:@escaping(WKPermissionDecision)->Void){
        decisionHandler(.deny)
    }
    func stop() {
        stopped=true;currentNavigation=nil;view.stopLoading();loading=false
    }
    func webView(_ webView:WKWebView,didStartProvisionalNavigation navigation:WKNavigation!) {
        currentNavigation=navigation;stopped=false;loading=true;error=nil
    }
    func webView(_ webView:WKWebView,didCommit navigation:WKNavigation!) {
        guard !stopped,currentNavigation===navigation else{return}
        location=webView.url;canGoBack=webView.canGoBack;canGoForward=webView.canGoForward}
    func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!) {
        guard !stopped,currentNavigation===navigation else{return}
        loading=false;location=webView.url;canGoBack=webView.canGoBack;canGoForward=webView.canGoForward
    }
    func webView(_ webView:WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error) {failed(navigation,error:error)}
    func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error) {failed(navigation,error:error)}
    func webViewWebContentProcessDidTerminate(_ webView:WKWebView) {loading=false;error="网页进程已退出，可重新载入。"}
    private func failed(_ navigation:WKNavigation?,error:Error) {
        guard !stopped,currentNavigation===navigation else{return}
        loading=false
        let code=(error as NSError).code
        if code==NSURLErrorAppTransportSecurityRequiresSecureConnection {self.error="该地址要求 HTTPS。"}
        else if code != NSURLErrorCancelled {self.error="页面未能载入。请检查地址或网络后重试。"}
    }
}

struct WorkspaceWebView:NSViewRepresentable {
    let web:IslandWebPage
    func makeNSView(context:Context)->WKWebView {web.view}
    func updateNSView(_ view:WKWebView,context:Context) {}
}
