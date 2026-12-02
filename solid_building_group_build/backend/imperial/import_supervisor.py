"""Own one import process tree; kill it on cancellation or parent death (Windows)."""
import ctypes
from ctypes import wintypes as W
import json
import os
from pathlib import Path
import subprocess
import sys
import time

if os.name == 'nt':
    import msvcrt
    K = ctypes.WinDLL('kernel32', use_last_error=True)
    class STARTUPINFO(ctypes.Structure):
        _fields_=[('cb',W.DWORD),('lpReserved',W.LPWSTR),('lpDesktop',W.LPWSTR),('lpTitle',W.LPWSTR),('dwX',W.DWORD),('dwY',W.DWORD),('dwXSize',W.DWORD),('dwYSize',W.DWORD),('dwXCountChars',W.DWORD),('dwYCountChars',W.DWORD),('dwFillAttribute',W.DWORD),('dwFlags',W.DWORD),('wShowWindow',W.WORD),('cbReserved2',W.WORD),('lpReserved2',ctypes.POINTER(ctypes.c_byte)),('hStdInput',W.HANDLE),('hStdOutput',W.HANDLE),('hStdError',W.HANDLE)]
    class STARTUPINFOEX(ctypes.Structure):
        _fields_=[('StartupInfo',STARTUPINFO),('lpAttributeList',ctypes.c_void_p)]
    class PROCESS_INFORMATION(ctypes.Structure):
        _fields_=[('hProcess',W.HANDLE),('hThread',W.HANDLE),('dwProcessId',W.DWORD),('dwThreadId',W.DWORD)]
    class BASIC_LIMIT(ctypes.Structure):
        _fields_=[('PerProcessUserTimeLimit',ctypes.c_longlong),('PerJobUserTimeLimit',ctypes.c_longlong),('LimitFlags',W.DWORD),('MinimumWorkingSetSize',ctypes.c_size_t),('MaximumWorkingSetSize',ctypes.c_size_t),('ActiveProcessLimit',W.DWORD),('Affinity',ctypes.c_size_t),('PriorityClass',W.DWORD),('SchedulingClass',W.DWORD)]
    class IO_COUNTERS(ctypes.Structure):
        _fields_=[(name,ctypes.c_ulonglong) for name in ('ReadOperationCount','WriteOperationCount','OtherOperationCount','ReadTransferCount','WriteTransferCount','OtherTransferCount')]
    class EXTENDED_LIMIT(ctypes.Structure):
        _fields_=[('BasicLimitInformation',BASIC_LIMIT),('IoInfo',IO_COUNTERS),('ProcessMemoryLimit',ctypes.c_size_t),('JobMemoryLimit',ctypes.c_size_t),('PeakProcessMemoryUsed',ctypes.c_size_t),('PeakJobMemoryUsed',ctypes.c_size_t)]
    K.CreateJobObjectW.argtypes=[ctypes.c_void_p,W.LPCWSTR]; K.CreateJobObjectW.restype=W.HANDLE
    K.OpenProcess.argtypes=[W.DWORD,W.BOOL,W.DWORD]; K.OpenProcess.restype=W.HANDLE
    K.CreateProcessW.argtypes=[W.LPCWSTR,W.LPWSTR,ctypes.c_void_p,ctypes.c_void_p,W.BOOL,W.DWORD,ctypes.c_void_p,W.LPCWSTR,ctypes.POINTER(STARTUPINFO),ctypes.POINTER(PROCESS_INFORMATION)]; K.CreateProcessW.restype=W.BOOL
    K.InitializeProcThreadAttributeList.argtypes=[ctypes.c_void_p,W.DWORD,W.DWORD,ctypes.POINTER(ctypes.c_size_t)]
    K.UpdateProcThreadAttribute.argtypes=[ctypes.c_void_p,W.DWORD,ctypes.c_size_t,ctypes.c_void_p,ctypes.c_size_t,ctypes.c_void_p,ctypes.c_void_p]
    K.DeleteProcThreadAttributeList.argtypes=[ctypes.c_void_p]
    K.SetInformationJobObject.argtypes=[W.HANDLE,ctypes.c_int,ctypes.c_void_p,W.DWORD]
    K.WaitForSingleObject.argtypes=[W.HANDLE,W.DWORD]; K.WaitForSingleObject.restype=W.DWORD
    K.GetExitCodeProcess.argtypes=[W.HANDLE,ctypes.POINTER(W.DWORD)]
    K.TerminateJobObject.argtypes=[W.HANDLE,W.UINT]
    K.CloseHandle.argtypes=[W.HANDLE]

def checked(value):
    if not value:
        raise ctypes.WinError(ctypes.get_last_error())
    return value

def supervise(request):
    if os.name != 'nt':
        raise RuntimeError('The import supervisor requires Windows.')
    parent=job=attributes=None
    log_file=input_file=None
    process=PROCESS_INFORMATION()
    result={'request_id':request['request_id'],'status':'error'}
    try:
        # Retain a handle to this parent instance, avoiding PID-reuse polling.
        parent=checked(K.OpenProcess(0x100000,False,int(request['parent_pid'])))
        if K.WaitForSingleObject(parent,0)!=258:
            result['status']='parent_exited'; return result
        if Path(request['cancel_path']).exists():
            result['status']='cancelled'; return result
        job=checked(K.CreateJobObjectW(None,None))
        limit=EXTENDED_LIMIT();limit.BasicLimitInformation.LimitFlags=0x2000
        checked(K.SetInformationJobObject(job,9,ctypes.byref(limit),ctypes.sizeof(limit)))
        size=ctypes.c_size_t()
        K.InitializeProcThreadAttributeList(None,1,0,ctypes.byref(size))
        attribute_buffer=ctypes.create_string_buffer(size.value)
        checked(K.InitializeProcThreadAttributeList(attribute_buffer,1,0,ctypes.byref(size)))
        attributes=attribute_buffer
        jobs=(W.HANDLE*1)(job)
        # Windows 10+ assigns the child to this job atomically at creation.
        # Even supervisor death during CreateProcess cannot strand a child.
        checked(K.UpdateProcThreadAttribute(attributes,0,0x2000D,ctypes.byref(jobs),ctypes.sizeof(jobs),None,None))
        startup=STARTUPINFOEX();startup.StartupInfo.cb=ctypes.sizeof(startup);startup.lpAttributeList=ctypes.cast(attributes,ctypes.c_void_p)
        log_path=Path(request['result_path']).with_suffix('.log')
        log_file=log_path.open('wb');input_file=open(os.devnull,'rb')
        log_handle=msvcrt.get_osfhandle(log_file.fileno());input_handle=msvcrt.get_osfhandle(input_file.fileno())
        os.set_handle_inheritable(log_handle,True);os.set_handle_inheritable(input_handle,True)
        startup.StartupInfo.dwFlags=0x100
        startup.StartupInfo.hStdInput=input_handle;startup.StartupInfo.hStdOutput=log_handle;startup.StartupInfo.hStdError=log_handle
        result['log_path']=str(log_path)
        command=ctypes.create_unicode_buffer(subprocess.list2cmdline(request['command']))
        checked(K.CreateProcessW(None,command,None,None,True,0x08000000|0x80000,None,None,ctypes.cast(ctypes.byref(startup),ctypes.POINTER(STARTUPINFO)),ctypes.byref(process)))
        result['child_pid']=process.dwProcessId
        while K.WaitForSingleObject(process.hProcess,100)==258:
            if Path(request['cancel_path']).exists():
                result['status']='cancelled';K.TerminateJobObject(job,1);break
            if K.WaitForSingleObject(parent,0)!=258:
                result['status']='parent_exited';K.TerminateJobObject(job,1);break
        else:
            code=W.DWORD();checked(K.GetExitCodeProcess(process.hProcess,ctypes.byref(code)))
            result.update(status='completed' if code.value==0 else 'failed',exit_code=code.value)
        return result
    finally:
        # Kill-on-close also handles unexpected supervisor termination and any
        # surviving grandchild after the direct builder has already exited.
        if input_file: input_file.close()
        if log_file: log_file.close()
        if attributes: K.DeleteProcThreadAttributeList(attributes)
        if job: K.CloseHandle(job)
        for handle in (process.hThread,process.hProcess,parent):
            if handle: K.CloseHandle(handle)

def main():
    request=json.loads(Path(sys.argv[1]).read_text(encoding='utf-8'))
    try:
        result=supervise(request)
    except Exception as error:
        result={'request_id':request['request_id'],'status':'error','error':str(error)}
    if result.get('status') in ('failed','error') and result.get('log_path'):
        result['error']=Path(result['log_path']).read_text(encoding='utf-8',errors='replace')[-2000:] or result.get('error','Import process failed.')
    Path(request['result_path']).write_text(json.dumps(result),encoding='utf-8')
    return 0 if result['status']=='completed' else 1

if __name__=='__main__':
    raise SystemExit(main())
