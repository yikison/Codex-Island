import Foundation
import SQLite3

struct DesktopSidebar:Equatable {
    struct Project:Equatable,Identifiable {
        let id:String
        let name:String
        var roots:[String]
        var expanded:Bool

        var sidebarID:String {"project:"+id}
    }
    var projects:[Project]=[]
    var pins:[String]=[]
    private var assignments:[String:String]=[:]
    private var projectless:Set<String>=[]
    private var projectsByID:[String:Project]=[:]
    private var orderedRoots:[(path:String,id:String)]=[]

    static func ==(lhs:Self,rhs:Self)->Bool {
        lhs.projects==rhs.projects && lhs.pins==rhs.pins && lhs.assignments==rhs.assignments && lhs.projectless==rhs.projectless
    }

    func project(for id:String,directory:String,indexedID:String)->Project? {
        if let project=assignedProject(for:id,indexedID:indexedID) {return project}
        return excludesRoot(id) ? nil:rootProject(directory)
    }

    func excludesRoot(_ id:String)->Bool {projectless.contains(id)}
    func assignedProject(for id:String,indexedID:String)->Project? {
        if let project=projectsByID[indexedID] {return project}
        if let assignment=assignments[id],let project=projectsByID[assignment] {return project}
        return nil
    }
    func rootProject(_ directory:String)->Project? {
        guard !directory.isEmpty,
              let root=orderedRoots.first(where:{directory==$0.path || directory.hasPrefix($0.path+"/")}) else{return nil}
        return projectsByID[root.id]
    }

    static func load(from db:OpaquePointer?,desktopDirectory:URL)->Self? {
        var statement:OpaquePointer?
        let sql="""
            SELECT p.id,p.name,r.path FROM projects p LEFT JOIN project_roots r ON p.id=r.project_id
            ORDER BY p.position,p.id,r.position
            """
        guard sqlite3_prepare_v2(db,sql,-1,&statement,nil)==SQLITE_OK else{return nil}
        defer{sqlite3_finalize(statement)}
        var result=Self(),indices:[String:Int]=[:]
        let preferences=settings(at:desktopDirectory.appendingPathComponent(".codex-global-state.sqlite"))
        let prefix="sidebar-project-expanded-v1-codex:"
        let legacy=(preferences["app-server-project-id-by-legacy-project-id-by-host"] as? [String:[String:String]])?["local:"+desktopDirectory.path] ?? [:]
        var expansions:[String:Bool]=[:]
        for (key,value) in preferences where key.hasPrefix(prefix) {
            let id=String(key.dropFirst(prefix.count))
            if let expanded=value as? Bool,let migrated=legacy[id] {expansions[migrated]=expanded}
        }
        for (key,value) in preferences where key.hasPrefix(prefix) {
            let id=String(key.dropFirst(prefix.count))
            if let expanded=value as? Bool {expansions[id]=expanded}
        }
        func string(_ index:Int32)->String {sqlite3_column_text(statement,index).map{String(cString:$0)} ?? ""}
        var step=sqlite3_step(statement)
        while step==SQLITE_ROW {
            let id=string(0),name=string(1),path=SidebarProject.directory(string(2))
            if let index=indices[id] {
                if !path.isEmpty {result.projects[index].roots.append(path)}
            } else {
                indices[id]=result.projects.count
                result.projects.append(Project(id:id,name:name,roots:path.isEmpty ? []:[path],expanded:expansions[id] ?? false))
            }
            step=sqlite3_step(statement)
        }
        guard step==SQLITE_DONE else{return nil}
        result.projectsByID=Dictionary(uniqueKeysWithValues:result.projects.map{($0.id,$0)})
        let roots=result.projects.flatMap{project in project.roots.map{(path:$0,id:project.id)}}
        // Prefer the most specific root; for equal roots prefer the earlier project.
        result.orderedRoots=roots.enumerated().sorted{
            $0.element.path.count==$1.element.path.count ? $0.offset<$1.offset:$0.element.path.count>$1.element.path.count
        }.map(\.element)
        let rawAssignments=preferences["thread-project-assignments"] as? [String:[String:String]] ?? [:]
        result.assignments=rawAssignments.compactMapValues{ entry in
            guard let id=entry["projectId"] else{return nil}
            return legacy[id] ?? id
        }
        result.projectless=Set(preferences["projectless-thread-ids"] as? [String] ?? [])
        let pins=preferences["app-server-pinned-thread-order-v1"] as? [String] ?? []
        result.pins=pins
        return result
    }

    private static func settings(at url:URL)->[String:Any] {
        var db:OpaquePointer?
        let opened=sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READONLY,nil)
        defer{sqlite3_close(db)}
        guard opened==SQLITE_OK else{return [:]}
        var statement:OpaquePointer?
        let sql="""
            SELECT key,value FROM settings WHERE key IN (
                'app-server-pinned-thread-order-v1','projectless-thread-ids',
                'thread-project-assignments','app-server-project-id-by-legacy-project-id-by-host'
            ) OR key GLOB 'sidebar-project-expanded-v1-codex:*'
            """
        guard sqlite3_prepare_v2(db,sql,-1,&statement,nil)==SQLITE_OK else{return [:]}
        defer{sqlite3_finalize(statement)}
        var settings:[String:Any]=[:]
        while sqlite3_step(statement)==SQLITE_ROW {
            guard let key=sqlite3_column_text(statement,0),let value=sqlite3_column_text(statement,1),
                  let decoded=try? JSONSerialization.jsonObject(with:Data(String(cString:value).utf8),options:.fragmentsAllowed) else{continue}
            settings[String(cString:key)]=decoded
        }
        return settings
    }
}
