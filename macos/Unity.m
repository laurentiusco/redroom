// Single translation unit for Objective-C host sources so clang -Oz can inline
// cross-file helpers, merge constants, and eliminate duplicate Obj-C metadata.
#include "Platform.m"
#include "Images.m"
#include "Photos.m"
#include "Sidebar.m"
#include "Grid.m"
#include "Video.m"
#include "Canvas.m"
#include "Tools.m"
#include "Updater.m"
#include "Menus.m"
#include "Window.m"
#include "App.m"
