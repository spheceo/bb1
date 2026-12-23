// "bb1 mic": the microphone apps on this Mac see when the computer connected to it shares its own.
// Two devices with one buffer: apps record from "bb1 mic", and bb1 plays into a hidden one
// (Host/MicPlayer.swift finds it by its UID, "bb1 mic_2_UID"). Built by scripts/bundle.sh, installed
// into /Library/Audio/Plug-Ins/HAL by Host/MicDriver.swift.
//
// Changed something here or in loopback.c? Raise CFBundleVersion in Info.plist, so Macs that have the
// old one are offered the new one.

#define kDriver_Name "bb1 mic"
#define kManufacturer_Name "bb1"
#define kPlugIn_BundleID "com.bb1.mic"
#define kPlugIn_Icon "bb1-mic.icns"
#define kHas_Driver_Name_Format 0

// What apps see: a microphone, nothing to play to.
#define kDevice_Name "bb1 mic"
#define kDevice_HasInput 1
#define kDevice_HasOutput 0

// What bb1 plays into. Hidden, so it's in nobody's list of speakers.
#define kDevice2_Name "bb1 mic feed"
#define kDevice2_IsHidden 1
#define kDevice2_HasInput 0
#define kDevice2_HasOutput 1

#define kNumber_Of_Channels 2
#define kSampleRates 48000
#define kCanBeDefaultSystemDevice 0

#include "loopback.c"
