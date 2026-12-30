import AppKit

enum IslandEditingShortcuts {
    static func handle(_ event:NSEvent,responder:NSResponder?)->Bool {
        guard event.type == .keyDown,let responder=responder else{return false}
        let modifiers=event.modifierFlags.intersection([.command,.shift,.control,.option])
        guard modifiers == [.command] || modifiers == [.command,.shift] else{return false}
        if let editor=responder as? SubmitTextView,editor.handlePasteShortcut(event){return true}
        let action:Selector
        switch (event.keyCode,modifiers.contains(.shift)) {
        case (8,false):action=#selector(NSText.copy(_:))
        case (7,false):action=#selector(NSText.cut(_:))
        case (9,false):action=#selector(NSText.paste(_:))
        case (0,false):action=#selector(NSText.selectAll(_:))
        case (6,false):action=Selector(("undo:"))
        case (6,true):action=Selector(("redo:"))
        default:return false
        }
        // Limit the route to the focused responder chain, stopping at the window.
        var target:NSResponder?=responder
        while let current=target,!(current is NSWindow),!(current is NSApplication) {
            if current.responds(to:action) {
                if !event.isARepeat {current.perform(action,with:nil)}
                return true
            }
            target=current.nextResponder
        }
        if action==Selector(("undo:")),let manager=responder.undoManager,manager.canUndo {manager.undo();return true}
        if action==Selector(("redo:")),let manager=responder.undoManager,manager.canRedo {manager.redo();return true}
        return false
    }
}
