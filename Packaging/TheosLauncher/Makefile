# Theos Makefile for Personal Agent compiled non-root daemon launchers
# Supports all three Theos schemes:
#   RootHide (primary): make FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
#   Rootless (compat):  make FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
#   Rootful  (legacy):  make FINALPACKAGE=1

TARGET := iphone:clang:latest:16.1
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TOOL_NAME := agentd-launcher agent-execd-launcher

agentd-launcher_FILES := agentd-launcher.c
agentd-launcher_CFLAGS := -Wall -Wextra -Werror -DPA_PROGRAM='"agentd"'
agentd-launcher_CODESIGN_FLAGS := -S../Entitlements/agentd.entitlements

agent-execd-launcher_FILES := agentd-launcher.c
agent-execd-launcher_CFLAGS := -Wall -Wextra -Werror -DPA_PROGRAM='"agent-execd"'
agent-execd-launcher_CODESIGN_FLAGS := -S../Entitlements/agent-execd.entitlements

ifeq ($(THEOS_PACKAGE_SCHEME),rootless)
agentd-launcher_CFLAGS += -DPA_STATIC_PREFIX='"/var/jb"'
agent-execd-launcher_CFLAGS += -DPA_STATIC_PREFIX='"/var/jb"'
else ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
agentd-launcher_CFLAGS += -DPA_STATIC_PREFIX='""'
agent-execd-launcher_CFLAGS += -DPA_STATIC_PREFIX='""'
else
agentd-launcher_CFLAGS += -DPA_STATIC_PREFIX='""'
agent-execd-launcher_CFLAGS += -DPA_STATIC_PREFIX='""'
endif

include $(THEOS_MAKE_PATH)/tool.mk
