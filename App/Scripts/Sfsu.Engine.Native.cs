// Windows PowerShell 5.1 / .NET Framework. No credentials enter command lines.
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Globalization;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

namespace Sfsu.Engine {
 // Read-only WSD port identity query. No generic Xcv command is exposed.
 public static class PrinterDiscovery {
  [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)] struct Defaults { public string DataType; public IntPtr DevMode; public uint Access; }
  [DllImport("winspool.drv",EntryPoint="OpenPrinterW",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool OpenPort(string name,out IntPtr handle,ref Defaults defaults);
  [DllImport("winspool.drv",EntryPoint="XcvDataW",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool QueryPort(IntPtr handle,string command,IntPtr input,uint inputSize,[Out] byte[] output,uint outputSize,out uint needed,out uint status);
  [DllImport("winspool.drv",SetLastError=true)] static extern bool ClosePrinter(IntPtr handle);
  public static string ReadDeviceId(string portName) {
   if(String.IsNullOrEmpty(portName) || portName.Length>512 || !Regex.IsMatch(portName,@"\AWSD[-:][a-zA-Z0-9_.:{}-]+\z",RegexOptions.IgnoreCase|RegexOptions.CultureInvariant)) throw new ArgumentException("A local WSD port name is required.");
   IntPtr handle=IntPtr.Zero; var defaults=new Defaults { Access=1 };
   try {
    if(!OpenPort(",XcvPort "+portName,out handle,ref defaults)) throw new Win32Exception(Marshal.GetLastWin32Error());
    uint size=1024;
    for(int attempt=0;attempt<3;attempt++) {
     byte[] data=new byte[size];uint needed,status;
     bool ok=QueryPort(handle,"DeviceID",IntPtr.Zero,0,data,size,out needed,out status);
     int error=ok ? (int)status : Marshal.GetLastWin32Error();
     if(error==122 || (error==0 && needed>size)) {
      if(needed<=size || needed>65536 || (needed&1)!=0) throw new IOException("Invalid WSD identity buffer size.");
      size=needed;continue;
     }
     if(error!=0) throw new Win32Exception(error);
     if(needed<2 || needed>size || (needed&1)!=0 || data[needed-1]!=0 || data[needed-2]!=0) throw new IOException("Invalid WSD identity response.");
     return Encoding.Unicode.GetString(data,0,(int)needed-2);
    }
    throw new IOException("WSD identity response kept growing.");
   } finally { if(handle!=IntPtr.Zero) ClosePrinter(handle); }
  }
 }
 // Local prevalidation only. Windows still enforces its effective policy;
 // recreated accounts have no accessible source password history to compare.
 public static class LocalPasswords {
  public const string Requirements="Use 12-256 characters and at least 3 categories: uppercase, lowercase, digits, special characters, or uncased Unicode letters. Do not include the account name or any part of the display name.";
  static readonly Regex Special=new Regex("[!\"#$%&'()*+,./:;<=>?@\\[\\]\\\\^_`{|}~\\-]",RegexOptions.CultureInvariant);
  // Windows complexity rules: display name is split on commas, periods, dashes, underscores, pound signs and whitespace;
  // tokens shorter than 3 characters are ignored, and the account name is checked only when it is 3+ characters.
  static readonly Regex NameParts=new Regex(@"[\s,.\-_#\u2010-\u2015]+",RegexOptions.CultureInvariant);
  static bool Contains(char[] candidate,string value) {
   if(String.IsNullOrEmpty(value) || value.Length>candidate.Length) return false;
   for(int start=0;start<=candidate.Length-value.Length;start++) {
    int offset=0;
    while(offset<value.Length && Char.ToUpperInvariant(candidate[start+offset])==Char.ToUpperInvariant(value[offset])) offset++;
    if(offset==value.Length) return true;
   }
   return false;
  }
  public static string Validate(SecureString password,string accountName,string displayName) {
   if(password==null || password.Length==0 || password.Length>256) return "Enter a password of 12-256 characters.";
   IntPtr secret=IntPtr.Zero; char[] candidate=new char[password.Length];
   try {
    secret=Marshal.SecureStringToGlobalAllocUnicode(password); Marshal.Copy(secret,candidate,0,candidate.Length);
    bool upper=false,lower=false,digit=false,special=false,uncased=false; int count=0;
    for(int i=0;i<candidate.Length;i++) {
     // Only one Unicode scalar reaches regex/category APIs, never the password.
     int width=Char.IsHighSurrogate(candidate[i]) && i+1<candidate.Length && Char.IsLowSurrogate(candidate[i+1]) ? 2 : 1;
     string scalar=new string(candidate,i,width); UnicodeCategory category=CharUnicodeInfo.GetUnicodeCategory(scalar,0);
     if(category==UnicodeCategory.Control || category==UnicodeCategory.Surrogate) return "Passwords cannot contain control characters or invalid Unicode.";
     upper|=category==UnicodeCategory.UppercaseLetter; lower|=category==UnicodeCategory.LowercaseLetter;
     digit|=candidate[i]>='0' && candidate[i]<='9'; special|=Special.IsMatch(scalar);
     uncased|=category==UnicodeCategory.TitlecaseLetter || category==UnicodeCategory.ModifierLetter || category==UnicodeCategory.OtherLetter;
     count++; i+=width-1;
    }
    if(count<12) return "Use at least 12 characters.";
    if((upper?1:0)+(lower?1:0)+(digit?1:0)+(special?1:0)+(uncased?1:0)<3) return "Use at least 3 character categories: uppercase, lowercase, digits, special characters, or uncased Unicode letters.";
    if(accountName!=null && accountName.Length>=3 && Contains(candidate,accountName)) return "The password must not contain the account name (ignoring case).";
    foreach(string part in NameParts.Split(displayName ?? "")) {
     if(part.Length>=3 && Contains(candidate,part)) return "The password must not contain a display-name part (ignoring case).";
    }
    return "";
   } finally { Array.Clear(candidate,0,candidate.Length); if(secret!=IntPtr.Zero) Marshal.ZeroFreeGlobalAllocUnicode(secret); }
  }
 }
 public static class Locations {
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern SafeFileHandle CreateFile(string path,uint access,uint share,IntPtr security,uint mode,uint flags,IntPtr template);
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern uint GetFinalPathNameByHandle(SafeFileHandle file,StringBuilder name,uint length,uint flags);
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool GetDiskFreeSpaceEx(string path,out ulong available,out ulong total,out ulong free);
  public static ulong FreeBytes(string path) { ulong available,total,free; if(!GetDiskFreeSpaceEx(path,out available,out total,out free)) throw new Win32Exception(); return available; }
  public static string FinalDirectory(string path) {
   using(SafeFileHandle handle=CreateFile(path,0,7,IntPtr.Zero,3,0x02000000,IntPtr.Zero)) {
    if(handle.IsInvalid) throw new Win32Exception(); StringBuilder value=new StringBuilder(32768);
    uint count=GetFinalPathNameByHandle(handle,value,(uint)value.Capacity,0); if(count==0 || count>=value.Capacity) throw new Win32Exception();
    string result=value.ToString(); if(result.StartsWith(@"\\?\UNC\")) return @"\\"+result.Substring(8); if(result.StartsWith(@"\\?\")) return result.Substring(4); return result;
   }
  }
 }
 public sealed class NativeRun : IDisposable {
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct Startup {
   public int cb; public string reserved, desktop, title; public uint x,y,xSize,ySize,xCount,yCount,fill,flags;
   public ushort show,reservedSize; public IntPtr reserved2,input,output,error;
  }
  [StructLayout(LayoutKind.Sequential)] struct ProcessInfo { public IntPtr process,thread; public uint pid,tid; }
  [StructLayout(LayoutKind.Sequential)] struct BasicLimits { public long processTime,jobTime; public uint flags; public UIntPtr min,max; public uint active; public UIntPtr affinity; public uint priority,scheduling; }
  [StructLayout(LayoutKind.Sequential)] struct Io { public ulong a,b,c,d,e,f; }
  [StructLayout(LayoutKind.Sequential)] struct Limits { public BasicLimits basic; public Io io; public UIntPtr processMemory,jobMemory,peakProcess,peakJob; }
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern IntPtr CreateJobObject(IntPtr a,string name);
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job,int info,ref Limits data,uint size);
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool CreateProcess(string app,StringBuilder args,IntPtr p,IntPtr t,bool inherit,uint flags,IntPtr env,string cwd,ref Startup si,out ProcessInfo pi);
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool AssignProcessToJobObject(IntPtr job,IntPtr process);
  [DllImport("kernel32.dll",SetLastError=true)] static extern uint ResumeThread(IntPtr thread);
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool TerminateProcess(IntPtr process,uint code);
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool TerminateJobObject(IntPtr job,uint code);
  [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr handle,uint milliseconds);
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool GetExitCodeProcess(IntPtr process,out uint code);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
  IntPtr job=IntPtr.Zero, process=IntPtr.Zero;
  System.IO.Pipes.AnonymousPipeServerStream outputPipe,errorPipe;
  System.Threading.Tasks.Task<string> outputTask,errorTask;
  static string CaptureText(Stream stream) {
   var text=new StringBuilder(); var buffer=new char[4096];
   try { using(var reader=new StreamReader(stream,Encoding.Default,true)) { int count; while((count=reader.Read(buffer,0,buffer.Length))>0) { int keep=Math.Min(count,262144-text.Length); if(keep>0) text.Append(buffer,0,keep); } } }
   catch(IOException) { } catch(ObjectDisposedException) { }
   return text.ToString();
  }
  static string Captured(System.Threading.Tasks.Task<string> task) { if(task==null) return ""; return task.Wait(5000) ? task.Result : "[Output drain incomplete]"; }
  public string OutputText { get { return Captured(outputTask); } }
  public string ErrorText { get { return Captured(errorTask); } }
  public readonly uint Pid;
  public NativeRun(string executable,string arguments,string directory) : this(executable,arguments,directory,false) { }
  public NativeRun(string executable,string arguments,string directory,bool captureOutput) {
   ProcessInfo pi=new ProcessInfo();
   System.IO.Pipes.AnonymousPipeServerStream inputPipe=null;
   try {
    job=CreateJobObject(IntPtr.Zero,null); if(job==IntPtr.Zero) throw new Win32Exception();
    Limits limits=new Limits(); limits.basic.flags=0x2000; // KILL_ON_JOB_CLOSE
    if(!SetInformationJobObject(job,9,ref limits,(uint)Marshal.SizeOf(typeof(Limits)))) throw new Win32Exception();
    Startup si=new Startup(); si.cb=Marshal.SizeOf(typeof(Startup));
    if(captureOutput) {
     outputPipe=new System.IO.Pipes.AnonymousPipeServerStream(System.IO.Pipes.PipeDirection.In,HandleInheritability.Inheritable);
     errorPipe=new System.IO.Pipes.AnonymousPipeServerStream(System.IO.Pipes.PipeDirection.In,HandleInheritability.Inheritable);
     inputPipe=new System.IO.Pipes.AnonymousPipeServerStream(System.IO.Pipes.PipeDirection.Out,HandleInheritability.Inheritable);
     si.flags=0x100; si.output=outputPipe.ClientSafePipeHandle.DangerousGetHandle(); si.error=errorPipe.ClientSafePipeHandle.DangerousGetHandle(); si.input=inputPipe.ClientSafePipeHandle.DangerousGetHandle();
    }
    // Suspended creation closes the race in which mighost could escape the job.
    if(!CreateProcess(executable,new StringBuilder("\""+executable+"\" "+arguments),IntPtr.Zero,IntPtr.Zero,captureOutput,0x08000004,IntPtr.Zero,directory,ref si,out pi)) throw new Win32Exception();
    process=pi.process; Pid=pi.pid;
    if(!AssignProcessToJobObject(job,process)) throw new Win32Exception();
    if(captureOutput) {
     outputPipe.DisposeLocalCopyOfClientHandle(); errorPipe.DisposeLocalCopyOfClientHandle(); inputPipe.DisposeLocalCopyOfClientHandle(); inputPipe.Dispose(); inputPipe=null;
     Stream outputStream=outputPipe,errorStream=errorPipe;
     outputTask=System.Threading.Tasks.Task.Factory.StartNew(()=>CaptureText(outputStream));
     errorTask=System.Threading.Tasks.Task.Factory.StartNew(()=>CaptureText(errorStream));
    }
    if(ResumeThread(pi.thread)==UInt32.MaxValue) throw new Win32Exception();
   } catch { if(process!=IntPtr.Zero) TerminateProcess(process,1223); Dispose(); throw; }
   finally { if(inputPipe!=null) inputPipe.Dispose(); if(pi.thread!=IntPtr.Zero) CloseHandle(pi.thread); }
  }
  public bool Poll(int milliseconds) { uint result=WaitForSingleObject(process,(uint)milliseconds); if(result==UInt32.MaxValue) throw new Win32Exception(); return result==0; }
  public int ExitCode { get { uint code; if(!GetExitCodeProcess(process,out code)) throw new Win32Exception(); return unchecked((int)code); } }
  public void Dispose() {
   if(job!=IntPtr.Zero) { TerminateJobObject(job,1223); CloseHandle(job); job=IntPtr.Zero; }
   if(process!=IntPtr.Zero) { WaitForSingleObject(process,5000); CloseHandle(process); process=IntPtr.Zero; }
   if(outputPipe!=null) { outputPipe.Dispose();outputPipe=null; } if(errorPipe!=null) { errorPipe.Dispose();errorPipe=null; }
  }
 }

 public static class Accounts {
  [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)] struct User1 { public string name; public IntPtr password; public uint age,privilege; public string home,comment; public uint flags; public string script; }
  [StructLayout(LayoutKind.Sequential)] struct Flags { public uint value; }
  [StructLayout(LayoutKind.Sequential)] struct Member { public IntPtr sid; }
  [StructLayout(LayoutKind.Sequential)] struct Luid { public uint low; public int high; }
  [StructLayout(LayoutKind.Sequential)] struct Privilege { public uint count; public Luid luid; public uint attributes; }
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool OpenProcessToken(IntPtr process,uint access,out IntPtr token);
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr value);
  [DllImport("advapi32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool LookupPrivilegeValue(string system,string name,out Luid luid);
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool AdjustTokenPrivileges(IntPtr token,bool disable,ref Privilege state,uint size,IntPtr previous,IntPtr length);
  [DllImport("netapi32.dll",CharSet=CharSet.Unicode)] static extern int NetUserAdd(string server,int level,ref User1 user,out uint parameter);
  [DllImport("netapi32.dll",CharSet=CharSet.Unicode)] static extern int NetUserGetInfo(string server,string user,int level,out IntPtr buffer);
  [DllImport("netapi32.dll",CharSet=CharSet.Unicode)] static extern int NetUserSetInfo(string server,string user,int level,ref Flags flags,out uint parameter);
  [DllImport("netapi32.dll",CharSet=CharSet.Unicode)] static extern int NetLocalGroupAddMembers(string server,string group,int level,ref Member member,int total);
  [DllImport("netapi32.dll",CharSet=CharSet.Unicode)] static extern int NetLocalGroupDelMembers(string server,string group,int level,ref Member member,int total);
  [DllImport("netapi32.dll",CharSet=CharSet.Unicode)] static extern int NetLocalGroupGetMembers(string server,string group,int level,out IntPtr buffer,int size,out int read,out int total,IntPtr resume);
  [DllImport("netapi32.dll",CharSet=CharSet.Unicode)] static extern int NetUserGetLocalGroups(string server,string user,int level,uint flags,out IntPtr buffer,int size,out int read,out int total);
  [DllImport("netapi32.dll")] static extern int NetApiBufferFree(IntPtr buffer);
  [DllImport("advapi32.dll",CharSet=CharSet.Unicode)] static extern int RegLoadAppKey(string file,out SafeRegistryHandle key,int access,int options,int reserved);
  static void Check(int result,string action) { if(result!=0) throw new Win32Exception(result,action+" (Windows error "+result+")."); }
  public static RegistryKey OpenHive(string path) {
   SafeRegistryHandle handle; int result=RegLoadAppKey(path,out handle,0x20019,1,0);
   if(result!=0) { if(handle!=null) handle.Dispose(); Check(result,"Cannot inspect the user registry hive"); }
   try { return RegistryKey.FromHandle(handle,RegistryView.Registry64); } catch { handle.Dispose(); throw; }
  }
  public static void EnablePrivileges() {
   IntPtr token; if(!OpenProcessToken(GetCurrentProcess(),0x28,out token)) throw new Win32Exception();
   try { foreach(string name in new string[]{"SeBackupPrivilege","SeRestorePrivilege","SeSecurityPrivilege","SeTakeOwnershipPrivilege","SeDebugPrivilege"}) {
    Privilege state=new Privilege(); state.count=1; state.attributes=2;
    if(!LookupPrivilegeValue(null,name,out state.luid)) throw new Win32Exception();
    if(!AdjustTokenPrivileges(token,false,ref state,0,IntPtr.Zero,IntPtr.Zero) || Marshal.GetLastWin32Error()!=0) throw new Win32Exception(Marshal.GetLastWin32Error(),"Required USMT privilege unavailable: "+name);
   }} finally { CloseHandle(token); }
  }
  public static bool Exists(string name) {
   IntPtr buffer; int result=NetUserGetInfo(null,name,1,out buffer);
   if(buffer!=IntPtr.Zero) NetApiBufferFree(buffer);
   if(result==2221) return false; Check(result,"Cannot check local account"); return true;
  }
  public static string CreateDisabled(string name,SecureString password) {
   if(password==null || password.Length==0) throw new ArgumentException("A nonempty account password is required.");
   IntPtr secret=Marshal.SecureStringToGlobalAllocUnicode(password);
   try {
    User1 user=new User1(); user.name=name; user.password=secret; user.privilege=1; user.flags=0x203;
    uint parameter; Check(NetUserAdd(null,1,ref user,out parameter),"Cannot create the disabled local account; check the local password/account policy");
   } finally { Marshal.ZeroFreeGlobalAllocUnicode(secret); }
   try { return ((SecurityIdentifier)new NTAccount(Environment.MachineName,name).Translate(typeof(SecurityIdentifier))).Value; }
   catch { SetEnabled(name,false); throw; }
  }
  public static bool Enabled(string name) {
   IntPtr buffer; Check(NetUserGetInfo(null,name,1,out buffer),"Cannot read local account status");
   try { return (((User1)Marshal.PtrToStructure(buffer,typeof(User1))).flags & 2)==0; } finally { NetApiBufferFree(buffer); }
  }
  public static void SetEnabled(string name,bool enabled) {
   IntPtr buffer; Check(NetUserGetInfo(null,name,1,out buffer),"Cannot read local account flags"); Flags flags=new Flags();
   try { flags.value=((User1)Marshal.PtrToStructure(buffer,typeof(User1))).flags; } finally { NetApiBufferFree(buffer); }
   flags.value=enabled ? flags.value & ~2u : flags.value | 2u; uint parameter;
   Check(NetUserSetInfo(null,name,1008,ref flags,out parameter),"Cannot set local account enabled state");
  }
  static string GroupName(string sid) { string name=((NTAccount)new SecurityIdentifier(sid).Translate(typeof(NTAccount))).Value; return name.Substring(name.IndexOf('\\')+1); }
  public static void SetGroup(string accountSid,string groupSid,bool member) {
   SecurityIdentifier sid=new SecurityIdentifier(accountSid); byte[] data=new byte[sid.BinaryLength]; sid.GetBinaryForm(data,0);
   IntPtr pointer=Marshal.AllocHGlobal(data.Length);
   try { Marshal.Copy(data,0,pointer,data.Length); Member item=new Member(); item.sid=pointer;
    int result=member ? NetLocalGroupAddMembers(null,GroupName(groupSid),0,ref item,1) : NetLocalGroupDelMembers(null,GroupName(groupSid),0,ref item,1);
    if((member && result==1378) || (!member && result==1377)) return; Check(result,"Cannot apply local group membership");
   } finally { Marshal.FreeHGlobal(pointer); }
  }
  // Direct membership by SID. Level 0 returns SIDs only, so a domain account is
  // checked without looking its name up or contacting a domain controller.
  public static bool IsDirectMember(string accountSid,string groupSid) {
   SecurityIdentifier wanted=new SecurityIdentifier(accountSid);
   IntPtr buffer; int read,total; int result=NetLocalGroupGetMembers(null,GroupName(groupSid),0,out buffer,-1,out read,out total,IntPtr.Zero);
   try {
    Check(result,"Cannot read local group members");
    for(int i=0;i<read;i++) if(wanted.Equals(new SecurityIdentifier(Marshal.ReadIntPtr(buffer,i*IntPtr.Size)))) return true;
    return false;
   } finally { if(buffer!=IntPtr.Zero) NetApiBufferFree(buffer); }
  }
  public static bool IsAdministrator(string name) {
   IntPtr buffer; int read,total; Check(NetUserGetLocalGroups(null,name,0,1,out buffer,-1,out read,out total),"Cannot verify local groups");
   try { string admin=GroupName("S-1-5-32-544"); for(int i=0;i<read;i++) { string group=Marshal.PtrToStringUni(Marshal.ReadIntPtr(buffer,i*IntPtr.Size)); if(String.Equals(group,admin,StringComparison.OrdinalIgnoreCase)) return true; } return false; }
   finally { NetApiBufferFree(buffer); }
  }
 }

 // Owner and permissions of files and folders outside user profiles (D115).
 // Backup semantics honor the backup/restore rights enabled for the host, so a
 // folder that shuts administrators out can still be read and written. Links are
 // opened, never followed. Values are SDDL text with SIDs, never account names.
 public static class ItemSecurity {
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern SafeFileHandle CreateFile(string path,uint access,uint share,IntPtr security,uint mode,uint flags,IntPtr template);
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool GetKernelObjectSecurity(SafeFileHandle handle,uint parts,byte[] buffer,int size,out int needed);
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool SetKernelObjectSecurity(SafeFileHandle handle,uint parts,byte[] buffer);
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool GetVolumeInformation(string root,StringBuilder name,int nameSize,out uint serial,out uint length,out uint flags,StringBuilder system,int systemSize);
  static SafeFileHandle Open(string path,uint access) {
   string native=path.StartsWith(@"\\") ? path : @"\\?\"+path;
   SafeFileHandle handle=CreateFile(native,access,7,IntPtr.Zero,3,0x02200000,IntPtr.Zero);
   if(handle.IsInvalid) throw new Win32Exception();
   return handle;
  }
  public static string Read(string path) {
   using(SafeFileHandle handle=Open(path,0x20000)) {
    int size; GetKernelObjectSecurity(handle,5,null,0,out size); if(size==0) throw new Win32Exception();
    byte[] data=new byte[size]; if(!GetKernelObjectSecurity(handle,5,data,size,out size)) throw new Win32Exception();
    return new System.Security.AccessControl.RawSecurityDescriptor(data,0).GetSddlForm(System.Security.AccessControl.AccessControlSections.Owner|System.Security.AccessControl.AccessControlSections.Access);
   }
  }
  public static void Write(string path,string sddl) {
   var saved=new System.Security.AccessControl.RawSecurityDescriptor(sddl);
   if(saved.Owner==null || saved.DiscretionaryAcl==null) throw new InvalidOperationException("The saved owner or permissions are missing.");
   saved.SetFlags(saved.ControlFlags|System.Security.AccessControl.ControlFlags.DiscretionaryAclAutoInheritRequired);
   byte[] data=new byte[saved.BinaryLength]; saved.GetBinaryForm(data,0);
   using(SafeFileHandle handle=Open(path,0xC0000)) { if(!SetKernelObjectSecurity(handle,5,data)) throw new Win32Exception(); }
  }
  // File system name of the volume holding a local or UNC folder, such as NTFS,
  // exFAT or FAT32. Empty when Windows cannot tell.
  public static string FileSystem(string root) {
   var name=new StringBuilder(261); var system=new StringBuilder(261); uint serial,length,flags;
   if(!GetVolumeInformation(root,name,name.Capacity,out serial,out length,out flags,system,system.Capacity)) return "";
   return system.ToString();
  }
 }
}
