//  ISHBridgingHeader.h
//  zzuu-ssh — iSH module bridging header.
//
//  Exposes the iSH ObjC/C bridge to Swift (ISHRuntime.swift,
//  RootfsManager.swift, ISHSession.swift).
//
//  Adapted from dsh-go's Runner-Bridging-Header.h: the
//  GeneratedPluginRegistrant.h import (old plugin registrant) and the
//  dsh_phone_self_runner.h import (dsh-go phone self-runner) are
//  dropped — neither exists in this module.
//
//  BUILD NOTE: <sqlite3.h> requires linking libsqlite3.tbd, and the
//  ISH headers require HEADER_SEARCH_PATHS to include
//  IShArtifacts/include (see ISHKernel.h's build notes). Both are
//  wired in the app target (see README.md "Xcode 构建设置").

#import <sqlite3.h>

#import "ISHKernel.h"
#import "ISHShellExecutor.h"
#import "ISHFakefsMeta.h"
#import "ISHCrashHandler.h"
#import "ISHZip.h"
