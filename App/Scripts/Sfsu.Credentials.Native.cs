using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security;

namespace Sfsu.SignIn {
 public sealed class PromptFocus : IDisposable {
  readonly IntPtr owner; readonly DateTime deadline;
  System.Threading.Timer timer; int stopped,checking,attempted;
  public bool Attempted { get { return System.Threading.Interlocked.CompareExchange(ref attempted,0,0)!=0; } }
  public bool IsActive { get { return System.Threading.Interlocked.CompareExchange(ref stopped,0,0)==0; } }
  public PromptFocus(IntPtr parent) : this(parent,10000) { }
  internal PromptFocus(IntPtr parent,int milliseconds) {
   if(parent==IntPtr.Zero) throw new ArgumentException("Credential activation requires an owner window.");
   owner=parent; deadline=DateTime.UtcNow.AddMilliseconds(milliseconds);
   // Native CredUI can block the calling thread in a brokered modal call.
   // Poll on a managed timer thread, independent of that thread's message pump.
   timer=new System.Threading.Timer(Check,null,50,50);
   if(!IsActive) timer.Dispose();
  }
  void Check(object state) {
   if(System.Threading.Interlocked.CompareExchange(ref checking,1,0)!=0) return;
   try {
    if(!IsActive) return;
    if(DateTime.UtcNow>=deadline) { Dispose(); return; }
    if(Native.FocusCredentialDialog(owner)) { System.Threading.Interlocked.Exchange(ref attempted,1); Dispose(); }
   } catch { Dispose(); }
   finally { System.Threading.Interlocked.Exchange(ref checking,0); }
  }
  public void Dispose() { System.Threading.Interlocked.Exchange(ref stopped,1); var current=timer; if(current!=null) current.Dispose(); }
 }
 public sealed class Credential : IDisposable {
  public string UserName { get; private set; }
  public SecureString Password { get; private set; }
  internal Credential(string user, SecureString password) { UserName=user; Password=password; }
  public SecureString TakePassword() { SecureString value=Password; Password=null; return value; }
  public void Dispose() { if(Password!=null) { Password.Dispose(); Password=null; } }
 }
 public static class Native {
  [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr window,uint command);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
  [DllImport("user32.dll")] static extern bool IsWindowEnabled(IntPtr window);
  [DllImport("user32.dll")] static extern bool IsChild(IntPtr parent,IntPtr window);
  [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr window);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
  [DllImport("user32.dll")] static extern IntPtr SetActiveWindow(IntPtr window);
  [DllImport("user32.dll")] static extern IntPtr SetFocus(IntPtr window);
  [DllImport("user32.dll")] static extern IntPtr GetFocus();
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window,out uint process);
  [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
  public static bool FocusCredentialDialog(IntPtr owner) {
   if(owner==IntPtr.Zero) return false;
   IntPtr dialog=owner;
   // Modal CredUI can be brokered. Follow only enabled popups owned by our
   // temporary HWND; never select a window by title or another app's prompt.
   for(int i=0;i<16;i++) { IntPtr next=GetWindow(dialog,6); if(next==IntPtr.Zero || next==dialog) break; dialog=next; }
   if(dialog==owner || !IsWindowVisible(dialog) || !IsWindowEnabled(dialog)) return false;
   IntPtr ancestor=dialog; bool owned=false;
   for(int i=0;i<16 && ancestor!=IntPtr.Zero;i++) { ancestor=GetWindow(ancestor,4); if(ancestor==owner) { owned=true; break; } }
   if(!owned) return false;
   uint process; uint thread=GetWindowThreadProcessId(dialog,out process);
   IntPtr focus=thread==GetCurrentThreadId() ? GetFocus() : IntPtr.Zero;
   if(focus!=IntPtr.Zero && focus!=dialog && !IsChild(dialog,focus)) focus=IntPtr.Zero;
   BringWindowToTop(dialog); SetForegroundWindow(dialog);
   if(thread==GetCurrentThreadId()) { SetActiveWindow(dialog); if(focus!=IntPtr.Zero) SetFocus(focus); }
   return true; // One attempt once the real popup exists, even if Windows denies foreground.
  }
  [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]
  struct UiInfo { public int Size; public IntPtr Parent; public string Message, Caption; public IntPtr Banner; }
  [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]
  struct Resource { public int Scope,Type,DisplayType,Usage; public string Local,Remote,Comment,Provider; }
  [DllImport("credui.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
  static extern int CredUIPromptForWindowsCredentialsW(ref UiInfo info,int error,ref uint package,IntPtr input,uint inputSize,out IntPtr output,out uint outputSize,ref bool save,uint flags);
  [DllImport("credui.dll",CharSet=CharSet.Unicode,ExactSpelling=true,SetLastError=true)]
  [return:MarshalAs(UnmanagedType.Bool)]
  static extern bool CredUnPackAuthenticationBufferW(uint flags,IntPtr buffer,uint size,IntPtr user,ref uint userSize,IntPtr domain,ref uint domainSize,IntPtr password,ref uint passwordSize);
  [DllImport("mpr.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
  static extern int WNetAddConnection2W(ref Resource resource,IntPtr password,string user,uint flags);
  static void ClearFree(IntPtr value,int bytes,bool taskMemory) {
   if(value==IntPtr.Zero) return;
   try { for(int i=0;i<bytes;i++) Marshal.WriteByte(value,i,0); }
   finally { if(taskMemory) Marshal.FreeCoTaskMem(value); else Marshal.FreeHGlobal(value); }
  }
  internal static Credential Unpack(IntPtr buffer,uint size) {
   uint users=0,domains=0,passwords=0;
   bool measured=CredUnPackAuthenticationBufferW(0,buffer,size,IntPtr.Zero,ref users,IntPtr.Zero,ref domains,IntPtr.Zero,ref passwords);
   if(!measured && Marshal.GetLastWin32Error()!=122) throw new InvalidOperationException("Windows could not read the supplied username/password credentials. Use your university UPN and password.");
   if(users<1 || users>4096 || domains>4096 || passwords<1 || passwords>4097) throw new InvalidOperationException("The Windows credential result has an unsupported size.");
   int ub=checked((int)users*2),db=checked((int)Math.Max(domains,1)*2),pb=checked((int)passwords*2);
   IntPtr user=IntPtr.Zero,domain=IntPtr.Zero,password=IntPtr.Zero;
   SecureString secret=null;
   try {
    user=Marshal.AllocHGlobal(ub); domain=Marshal.AllocHGlobal(db); password=Marshal.AllocHGlobal(pb);
    for(int i=0;i<ub;i++) Marshal.WriteByte(user,i,0);
    for(int i=0;i<db;i++) Marshal.WriteByte(domain,i,0);
    for(int i=0;i<pb;i++) Marshal.WriteByte(password,i,0);
    if(!CredUnPackAuthenticationBufferW(0,buffer,size,user,ref users,domain,ref domains,password,ref passwords)) throw new InvalidOperationException("Windows could not unpack the supplied credentials.");
    string name=Marshal.PtrToStringUni(user)??String.Empty,realm=Marshal.PtrToStringUni(domain)??String.Empty;
    if(!String.IsNullOrEmpty(realm) && name.IndexOf('@')<0 && name.IndexOf('\\')<0) name=realm+"\\"+name;
    secret=new SecureString();
    for(int i=0;i<pb/2;i++) { char c=(char)Marshal.ReadInt16(password,i*2); if(c=='\0') break; secret.AppendChar(c); }
    if(String.IsNullOrWhiteSpace(name) || secret.Length==0) throw new InvalidOperationException("Enter your university UPN and password.");
    secret.MakeReadOnly(); Credential result=new Credential(name,secret); secret=null; return result;
   } finally { if(secret!=null) secret.Dispose(); ClearFree(password,pb,false); ClearFree(domain,db,false); ClearFree(user,ub,false); }
  }
  public static Credential Prompt(string message,IntPtr parent) {
   if(parent==IntPtr.Zero) throw new ArgumentException("Windows credential sign-in requires an owner window.");
   UiInfo info=new UiInfo(); info.Size=Marshal.SizeOf(typeof(UiInfo)); info.Parent=parent; info.Caption="SFSU USMT sign-in"; info.Message=message;
   uint package=0,size=0; IntPtr buffer=IntPtr.Zero; bool save=false;
   try {
    // Generic username/password credentials; no save checkbox or persistence.
    int result;
    using(var focus=new PromptFocus(parent)) {
     result=CredUIPromptForWindowsCredentialsW(ref info,0,ref package,IntPtr.Zero,0,out buffer,out size,ref save,1);
    }
    if(result==1223) return null;
    if(result!=0) throw new Win32Exception(result,"Windows credential sign-in could not open (Windows error "+result+").");
    if(buffer==IntPtr.Zero || size==0 || size>1048576) throw new InvalidOperationException("Windows returned an invalid credential buffer.");
    return Unpack(buffer,size);
   } finally { if(buffer!=IntPtr.Zero) { if(size<=Int32.MaxValue) ClearFree(buffer,(int)size,true); else Marshal.FreeCoTaskMem(buffer); } }
  }
  public static int Connect(string share,string user,SecureString password) {
   if(password==null || password.Length==0) throw new ArgumentException("A password is required for toolkit share authentication.");
   Resource resource=new Resource(); resource.Type=1; resource.Remote=share;
   IntPtr secret=Marshal.SecureStringToGlobalAllocUnicode(password);
   try { return WNetAddConnection2W(ref resource,secret,user,0); }
   finally { Marshal.ZeroFreeGlobalAllocUnicode(secret); }
  }
 }
}
