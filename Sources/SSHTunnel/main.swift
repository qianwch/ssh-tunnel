import Foundation

// askpass mode: when invoked by ssh via SSH_ASKPASS, print the password and exit immediately
if Askpass.runIfNeeded() { exit(0) }

SSHTunnelApp.main()
