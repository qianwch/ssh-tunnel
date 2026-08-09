import Foundation

// askpass 模式：被 ssh 以 SSH_ASKPASS 回调时输出密码后直接退出
if Askpass.runIfNeeded() { exit(0) }

SSHTunnelApp.main()
