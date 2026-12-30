#!/usr/bin/env python3
"""Persistent JSONL <-> existing local App Server bridge. Never starts a server."""
import math
import argparse, base64, hashlib, importlib.util, json, os, socket, sqlite3, sys, threading, time
from contextlib import closing
from pathlib import Path
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('island_ws', Path(__file__).with_name('probe-shared-backend.py'))
ws = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ws)
ALLOWED = {'account/rateLimits/read','thread/start','thread/loaded/list','thread/read','thread/resume','thread/turns/list','thread/items/list','model/list',
           'thread/settings/update','thread/queue/add','thread/queue/list','thread/queue/start','thread/queue/update',
           'thread/queue/delete','turn/steer'}
ALLOWED.update({'thread/realtime/start','thread/realtime/stop','thread/name/set',
                'turn/interrupt','permissionProfile/list','configRequirements/read','config/read'})
APPROVAL_METHODS = {'item/commandExecution/requestApproval', 'item/fileChange/requestApproval',
                    'item/permissions/requestApproval', 'item/tool/requestUserInput', 'mcpServer/elicitation/request'}

PROJECT_DATABASE = Path.home()/'.codex/state_5.sqlite'
output_lock=threading.Lock()
write_lock=threading.RLock()
raw_send=ws.send
def synchronized_send(*args,**kwargs):
    with write_lock:return raw_send(*args,**kwargs)
ws.send=synchronized_send
pending_requests={}
request_times={}
verified_source_roots={}

def answer_ids(item):
    # Project only exact structured replies. Never forward chat or answer text.
    content=item.get('content')
    if not isinstance(content,list):return []
    text='\n'.join(p['text'] for p in content if isinstance(p,dict) and p.get('type')=='text'
                   and isinstance(p.get('text'),str)).strip()
    start,end='<send_user_message_question_reply>','</send_user_message_question_reply>'
    if not text.startswith(start) or not text.endswith(end):return []
    try:
        values=json.loads(text[len(start):-len(end)])
        if isinstance(values,dict):values=[values]
        if not isinstance(values,list):return []
        ids=[]
        for value in values:
            if not isinstance(value,dict) or not all(isinstance(value.get(k),str) for k in ('questionItemId','question','answer')):return []
            key=value['questionItemId']
            parts=json.loads(key)
            if not (isinstance(parts,list) and len(parts)==3 and parts[0]=='request_user_input_async' and
                    isinstance(parts[1],str) and parts[1] and type(parts[2]) is int and parts[2]>=0):return []
            ids.append(key)
        return ids
    except (ValueError,RecursionError):
        return []

def widget_event(message, activity_thread=None):
    """Only forward events consumed by the widget; replies/requests are lossless.

    Token deltas and tool output are read from the local rollout by the history
    reader. Re-encoding all of them into the UI pipe delays RPC receipts and
    builds a second, unnecessary copy of the conversation in memory.
    """
    method=message.get('method')
    if method is None:
        return message
    if 'id' in message:
        return message if method in APPROVAL_METHODS else None
    params=message.get('params',{})
    thread=params.get('threadId')
    active={activity_thread} if isinstance(activity_thread,str) else (activity_thread or set())
    if method=='thread/status/changed' and isinstance(thread,str):
        status=params.get('status') or {}
        return {'method':method,'params':{'threadId':thread,'status':{
            k:status[k] for k in ('type','activeFlags') if k in status}}}
    if thread in active:
        if method in {'turn/started','turn/completed'}:
            turn=params.get('turn',{})
            return {'method':method,'params':{'threadId':thread,'turn':{
                k:turn.get(k) for k in ('id','status','startedAt','completedAt')}}}
        scope={k:params.get(k) for k in ('threadId','turnId')}
        if method=='item/agentMessage/delta':
            delta=params.get('delta')
            if isinstance(delta,str):
                return {'method':method,'params':dict(scope,itemId=params.get('itemId'),delta=delta[:640])}
        if method in {'item/started','item/completed'}:
            item=params.get('item',{})
            kind=item.get('type')
            # Project only the lifecycle marker. Never forward reasoning items.
            if kind=='reasoning':
                key=item.get('id')
                if isinstance(key,str) and key and all(isinstance(v,str) and v for v in scope.values()):
                    return {'method':'island/thinking','params':dict(scope,itemId=key,active=method=='item/started')}
                return None
            if kind in {'agentMessage','commandExecution','fileChange','mcpToolCall','dynamicToolCall',
                        'webSearch','collabToolCall','collabAgentToolCall','imageView'}:
                public={'id':item.get('id'),'type':kind}
                if kind=='agentMessage' and isinstance(item.get('text'),str):
                    public['text']=item['text'][:640]
                return {'method':method,'params':dict(scope,item=public)}
    if method in {'turn/started','turn/completed','thread/queue/changed','thread/closed','thread/archived','thread/deleted','thread/realtime/transcript/done'}:
        scope={'threadId':thread}
        if method in {'turn/started','turn/completed'}:
            turn=params.get('turn',{})
            scope['turn']={k:turn.get(k) for k in ('id','status')}
        return {'method':method,'params':scope}
    if method in {'thread/realtime/sdp','thread/realtime/error',
                  'thread/realtime/closed','thread/realtime/transcript/done',
                  'serverRequest/resolved','thread/settings/updated',
                  'account/rateLimits/updated','thread/queue/changed',
                  'turn/started','turn/completed','thread/closed'}:
        return message
    if method in {'item/started','item/completed'}:
        params=message.get('params',{})
        item=params.get('item',{})
        if item.get('type')=='reasoning' or (method=='item/started' and item.get('type')!='userMessage'):
            return None
        # These events only invalidate the disk snapshot. Approval requests and
        # their original payloads take the lossless request branch above.
        minimal={key:value for key,value in params.items() if key in {'threadId','turnId'}}
        minimal['item']={'type':item.get('type')}
        if item.get('type')=='userMessage' and isinstance(item.get('id'),str) and item['id']:
            ids=answer_ids(item)
            if ids:minimal['item']['answerIds']=ids
        return {'method':method,'params':minimal}
    return None

def matches_project_root(project_id, directory):
    if not isinstance(project_id,str) or not project_id or not isinstance(directory,str):
        return False
    root=Path(directory)
    if not root.is_absolute():
        return False
    try:
        if not root.is_dir():
            return False
        root=root.resolve()
        with closing(sqlite3.connect(PROJECT_DATABASE.as_uri()+'?mode=ro',uri=True,timeout=0.3)) as db:
            rows=db.execute("""SELECT r.path FROM project_roots r
                JOIN projects p ON p.id=r.project_id WHERE p.id=?""",(project_id,))
            return any(Path(path).resolve()==root for (path,) in rows if Path(path).is_absolute())
    except (OSError,RuntimeError,sqlite3.Error):
        return False

def valid_policy(value):
    if isinstance(value,str):
        return value in ('untrusted','on-request','never')
    if not isinstance(value,dict) or set(value)!={'granular'} or not isinstance(value['granular'],dict):
        return False
    fields=value['granular']
    required={'mcp_elicitations','rules','sandbox_approval'}
    return (required <= set(fields) <= required | {'request_permissions','skill_approval'}
            and all(type(item) is bool for item in fields.values()))


def allowed_request(method, params):
    if method not in ALLOWED:
        return False
    if not isinstance(params,dict):
        return False
    if method == 'thread/settings/update':
        # Model controls and an explicit named profile may use this method.
        # The permission menu may choose a validated profile and approval pair.
        # Reviewer, cwd, and raw sandbox overrides remain excluded.
        if type(params.get('threadId')) is not str or not params['threadId']:
            return False
        keys=set(params)-{'threadId'}
        if keys in ({'permissions'}, {'permissions','approvalPolicy'}):
            return (params['permissions'] in (':read-only', ':workspace', ':danger-full-access')
                    and ('approvalPolicy' not in params or valid_policy(params['approvalPolicy'])))
        return bool(keys) and keys <= {'model','effort','serviceTier'}
    if method == 'turn/interrupt':
        return set(params)=={'threadId','turnId'} and all(isinstance(v,str) and 0<len(v)<=128 for v in params.values())
    if method in ('config/read','permissionProfile/list'):
        valid=isinstance(params.get('cwd'),str) and Path(params['cwd']).is_absolute()
        return valid and (set(params)=={'cwd'} if method=='permissionProfile/list'
                          else set(params)=={'cwd','includeLayers'} and params.get('includeLayers') is False)
    if method == 'configRequirements/read':
        return not params
    if method == 'thread/start':
        if not isinstance(params,dict) or params.get('ephemeral') is not False:
            return False
        directory=Path.home()/'Library/Application Support/CodexIsland/语音想法'
        if set(params)=={'cwd','projectId','ephemeral'}:
            return params['cwd']==str(directory) and params['projectId'] is None
        if set(params)!={'cwd','projectId','ephemeral','historyMode'} or params['historyMode']!='paginated':
            return False
        if params['projectId'] is None:
            return params['cwd']==str(Path.home())
        return matches_project_root(params['projectId'],params['cwd'])
    if method == 'thread/name/set':
        return (isinstance(params,dict) and set(params)=={'threadId','name'}
                and isinstance(params.get('threadId'),str) and isinstance(params.get('name'),str)
                and 0<len(params['name'])<=40 and '<realtime_' not in params['name']
                and not params['name'].startswith('/'))
    if method == 'thread/realtime/start':
        return (isinstance(params,dict) and isinstance(params.get('threadId'),str)
                and params.get('version')=='v3' and params.get('outputModality')=='audio'
                and isinstance(params.get('transport'),dict) and params['transport'].get('type')=='webrtc'
                and isinstance(params['transport'].get('sdp'),str) and params['transport']['sdp'].startswith('v=0')
                and len(params['transport']['sdp'])<131072
                and set(params)<= {'threadId','version','outputModality','transport','voiceSessionId','flushTranscriptTailOnSessionEnd'})
    return True

def scope_key(identifier,thread):
    return (json.dumps(identifier,ensure_ascii=False),thread)


def drop_reasoning(turns):
    for turn in turns:
        if isinstance(turn.get('items'),list):
            turn['items']=[item for item in turn['items'] if item.get('type')!='reasoning']


def public_reply(message,method):
    if 'result' not in message:
        return message
    value=message['result']
    if method=='config/read':
        config=value.get('config',{})
        message['result']={'config':{key:config.get(key) for key in ('default_permissions','sandbox_mode','approval_policy')}}
    elif method=='configRequirements/read':
        config=value.get('requirements')
        keys=('allowedPermissionProfiles','allowedSandboxModes','allowedApprovalPolicies','defaultPermissions')
        message['result']={'requirements':{k:config.get(k) for k in keys} if isinstance(config,dict) else None,
                           'supportsIndependentSpeedModes':value.get('supportsIndependentSpeedModes')}
    elif method=='thread/items/list':
        value['data']=[row for row in value.get('data',[]) if row.get('item',{}).get('type')!='reasoning']
    elif method=='thread/turns/list':
        drop_reasoning(value.get('data',[]))
    elif method in ('thread/read','thread/start','thread/resume','thread/queue/start','turn/interrupt'):
        thread=value.get('thread') or {}
        drop_reasoning(thread.get('turns',[]))
        if isinstance(value.get('turn'),dict):
            drop_reasoning([value['turn']])
        if isinstance(value.get('initialTurnsPage'),dict):
            drop_reasoning(value['initialTurnsPage'].get('data',[]))
    return message


def valid_mcp_form(schema, content):
    if (not isinstance(schema,dict) or schema.get('type')!='object'
            or not set(schema)<={'type','properties','required','$schema'} or not isinstance(content,dict)):
        return False
    fields=schema.get('properties')
    required=schema.get('required')
    if required is None:
        required=[]
    if (not isinstance(fields,dict) or not 1<=len(fields)<=20
            or not isinstance(required,list) or not all(isinstance(key,str) for key in required)
            or not set(required)<=set(content)<=set(fields)):
        return False
    base={'type','title','description','default'}
    for name,field in fields.items():
        if not isinstance(field,dict):
            return False
        kind=field.get('type')
        present=name in content
        value=content.get(name)
        if kind=='string':
            if not set(field)<=base|{'minLength','maxLength','enum','format'} or field.get('format') is not None:
                return False
            options=field.get('enum')
            if options is not None and (not isinstance(options,list) or not options
                                       or not all(isinstance(option,str) for option in options)):
                return False
            lower=field.get('minLength')
            upper=field.get('maxLength')
            if present and (not isinstance(value,str) or len(value.encode('utf-8'))>16384
                            or lower is not None and len(value)<lower or upper is not None and len(value)>upper
                            or options is not None and value not in options):
                return False
        elif kind=='boolean':
            if not set(field)<=base or present and type(value) is not bool:
                return False
        elif kind in ('integer','number'):
            if not set(field)<=base|{'minimum','maximum'}:
                return False
            lower=field.get('minimum')
            upper=field.get('maximum')
            if present and (type(value) not in ((int,) if kind=='integer' else (float,int))
                            or not math.isfinite(value) or lower is not None and value<lower
                            or upper is not None and value>upper):
                return False
        else:
            return False
    return True


def valid_approval_response(method,result,params):
    if not isinstance(result,dict):
        return False
    if method=='item/commandExecution/requestApproval':
        return (set(result)=={'decision'} and result['decision'] in ('accept','decline','cancel')
                and result['decision'] in (params.get('availableDecisions') or ['accept','decline','cancel']))
    if method=='item/fileChange/requestApproval':
        return set(result)=={'decision'} and result['decision'] in ('accept','decline','cancel')
    if method=='item/permissions/requestApproval':
        return (set(result)=={'permissions','scope'} and result['scope']=='turn'
                and result['permissions'] in ({},params.get('permissions')))
    if method=='mcpServer/elicitation/request':
        if set(result)=={'action'} and result['action'] in ('decline','cancel'):
            return True
        try:
            return (params.get('mode')=='form' and set(result)=={'action','content'}
                    and result['action']=='accept'
                    and valid_mcp_form(params.get('requestedSchema'),result['content']))
        except (OverflowError,TypeError,ValueError):
            return False
    if method!='item/tool/requestUserInput' or set(result)!={'answers'} or not isinstance(result['answers'],dict):
        return False
    questions=params.get('questions')
    if not isinstance(questions,list) or not questions or len(questions)!=len(result['answers']):
        return False
    seen=set()
    for question in questions:
        key=question.get('id') if isinstance(question,dict) else None
        if not isinstance(key,str) or not key or key in seen:
            return False
        seen.add(key)
        response=result['answers'].get(key)
        if not isinstance(response,dict) or set(response)!={'answers'}:
            return False
        values=response['answers']
        if not isinstance(values,list) or len(values)!=1 or not isinstance(values[0],str) or not values[0].strip():
            return False
        choices=question.get('options')
        if choices and question.get('isOther') is not True:
            if not isinstance(choices,list) or not any(isinstance(o,dict) and o.get('label')==values[0] for o in choices):
                return False
    return True


def emit(value):
    with output_lock:
        print(json.dumps(value,ensure_ascii=False),flush=True)

def connect(path):
    sock=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM)
    sock.settimeout(6)
    sock.connect(str(path))
    nonce=base64.b64encode(os.urandom(16)).decode()
    sock.sendall(('GET /rpc HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: '+nonce+'\r\nSec-WebSocket-Version: 13\r\n\r\n').encode())
    head=bytearray()
    while not head.endswith(b'\r\n\r\n'):
        if len(head)>8192:raise ValueError('握手响应过大')
        head.extend(ws.exact(sock,1))
    lines=head.decode('ascii').split('\r\n')
    headers={k.lower():v.strip() for k,v in (line.split(':',1) for line in lines[1:] if ':' in line)}
    expected=base64.b64encode(hashlib.sha1((nonce+'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()
    if lines[0].split()[1]!='101' or headers.get('sec-websocket-accept')!=expected:raise ValueError('后台握手验证失败')
    ws.request(sock,'initialize',{'clientInfo':{'name':'codex_island','title':'Codex 灵动岛','version':'0.10.0'},'capabilities':{'experimentalApi':True,'optOutNotificationMethods':['item/reasoning/summaryTextDelta','item/reasoning/summaryPartAdded','item/reasoning/textDelta','rawResponseItem/completed']}},'island-init')
    ws.send(sock,b'{"method":"initialized","params":{}}')
    sock.settimeout(None)
    return sock

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--socket',type=Path,default=Path.home()/'.codex/app-server-control/app-server-control.sock')
    args=parser.parse_args()
    sock=connect(args.socket)
    activity_thread=set()
    emit({'islandConnection':'ready'})
    def reader():
        try:
            while True:
                message=ws.receive(sock)
                with write_lock:
                    method=message.get('method')
                    params=message.get('params',{})
                    if method is None and 'id' in message:
                        record=request_times.pop(json.dumps(message['id']),None)
                        if record is None:
                            continue
                        started,call,arguments=record
                        if call=='thread/read':
                            info=message.get('result',{}).get('thread',{})
                            thread=info.get('id')
                            if thread==arguments.get('threadId') and isinstance(info.get('cwd'),str):
                                if len(verified_source_roots)>=128:
                                    verified_source_roots.pop(next(iter(verified_source_roots)))
                                verified_source_roots[thread]=(info['cwd'],info.get('projectId'))
                        message=public_reply(message,call)
                        message['islandBridgeRoundTripMs']=(time.monotonic()-started)*1000
                    if method in APPROVAL_METHODS and 'id' in message:
                        pending_requests[scope_key(message['id'],params.get('threadId'))]=(method,params)
                    if method=='serverRequest/resolved':
                        pending_requests.pop(scope_key(params.get('requestId'),params.get('threadId')),None)
                    if method in ('turn/completed','thread/closed','thread/archived','thread/deleted'):
                        turn=params.get('turn',{}).get('id')
                        thread=params.get('threadId')
                        for key,(_,original) in list(pending_requests.items()):
                            if key[1]==thread and (method!='turn/completed' or (turn and original.get('turnId')==turn and (original.get('isBlocking',True) or params.get('turn',{}).get('status') in ('interrupted','failed')))):
                                pending_requests.pop(key,None)
                    event=widget_event(message,activity_thread)
                if event is not None:emit(event)
        except Exception:
            emit({'islandConnection':'closed'})
            os._exit(0)
    threading.Thread(target=reader,daemon=True).start()
    for raw in sys.stdin:
        value=json.loads(raw)
        if 'islandActivityThreads' in value:
            threads=value['islandActivityThreads']
            if isinstance(threads,list):
                activity_thread={x for x in threads[:32] if isinstance(x,str) and 0<len(x)<=128}
            continue
        method=value.get('method')
        if method is not None:
            source=value.pop('islandSideSource',None)
            parameters=value.get('params')
            verified=False
            with write_lock:
                if method=='thread/start' and isinstance(source,str) and isinstance(parameters,dict):
                    approved=verified_source_roots.get(source)
                    cwd=parameters.get('cwd')
                    verified=(approved is not None and approved==(cwd,parameters.get('projectId'))
                              and Path(cwd).is_absolute() and Path(cwd).is_dir()
                              and set(parameters)=={'cwd','projectId','ephemeral','historyMode'}
                              and parameters.get('ephemeral') is False and parameters.get('historyMode')=='paginated')
            if not (verified if source is not None else allowed_request(method,parameters)):
                emit({'id':value.get('id'),'error':{'code':-32601,'message':'小组件不支持此操作'}});continue
        elif 'result' not in value:
            continue
        with write_lock:
            if method is None:
                thread=value.pop('islandReplyThread',None)
                if not isinstance(thread,str) or not thread:
                    emit({'islandReplyRejected':value.get('id')});continue
                key=scope_key(value.get('id'),thread)
                saved=pending_requests.get(key)
                turn=value.pop('islandReplyTurn',None)
                if saved is None or turn != saved[1].get('turnId') or not valid_approval_response(saved[0],value['result'],saved[1]):
                    emit({'islandReplyRejected':value.get('id'),'threadId':thread,'turnId':turn});continue
                pending_requests.pop(key,None)
            elif 'id' in value:
                if len(request_times)>=128:request_times.pop(next(iter(request_times)))
                request_times[json.dumps(value['id'])]=(time.monotonic(),method,value.get('params',{}))
            ws.send(sock,json.dumps(value,ensure_ascii=False).encode())
    sock.close()

if __name__=='__main__':
    try:main()
    except Exception as error:emit({'islandConnection':'closed','reason':str(error)[:180]})
