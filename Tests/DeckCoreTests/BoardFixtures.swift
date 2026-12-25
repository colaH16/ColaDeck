/// Files in the exact shapes earlier versions wrote. Keep them literal: building them with
/// the current encoder would hide a change in how old files are read.
enum BoardFixtures {
    static let first = "00000000-0000-0000-0000-000000000000"
    static let second = "11111111-1111-1111-1111-111111111111"
    static let child = "22222222-2222-2222-2222-222222222222"
    static let server = "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"

    static let v1 = #"""
    {
      "layout" : {
        "locked" : [
          {"colorIndex" : 3, "symbol" : "fan.fill", "title" : "잠금 전용"},
          null, null, null, null, null, null, null, null, null, null, null, null, null, null
        ],
        "normal" : [
          {"colorIndex" : 0, "symbol" : "mic.slash.fill", "title" : "음소거"},
          null, null, null, null, null, null, null, null, null, null, null, null, null,
          {"colorIndex" : 5, "symbol" : "lightbulb.fill", "title" : "조명"}
        ]
      },
      "version" : 1
    }
    """#

    static let v2 = #"""
    {"version":2,"board":{
    "pages":["00000000-0000-0000-0000-000000000000","11111111-1111-1111-1111-111111111111"],
    "normalStart":"11111111-1111-1111-1111-111111111111",
    "lockedStart":"00000000-0000-0000-0000-000000000000",
    "panels":[
    {"id":"00000000-0000-0000-0000-000000000000","slots":[
    {"tile":{"title":"에어컨","symbol":"fan.fill","colorIndex":3},"kind":"regular","visible":true,
    "ha":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"climate.example","controlLocked":true,
    "presets":[{"entityID":"scene.example","title":"냉방","visible":true,"controlLocked":true},null,null,null,null,null],
    "presetPositions":[14,2,3,6,7,8]}},
    {"tile":{"title":"음소거","symbol":"mic.slash.fill","colorIndex":0},"kind":"regular","visible":true,
    "discord":{"action":"mute","muteWhileLocked":true}},
    {"tile":{"title":"OBS","symbol":"video","colorIndex":1},"kind":"regular","visible":false,"launchOBS":true},
    {"tile":{"title":"폴더","symbol":"folder.fill","colorIndex":2},"kind":"folder","visible":false,
    "child":"22222222-2222-2222-2222-222222222222"},
    null,null,null,null,null,null,null,null,null,
    {"tile":{"title":"다음","symbol":"chevron.right","colorIndex":0},"kind":"next","visible":true},
    {"tile":{"title":"이전","symbol":"chevron.left","colorIndex":0},"kind":"previous","visible":true}]},
    {"id":"22222222-2222-2222-2222-222222222222","slots":[
    {"tile":{"title":"뒤로","symbol":"chevron.left","colorIndex":0},"kind":"back","visible":true},
    null,null,null,null,null,null,null,null,null,null,null,null,null,null]},
    {"id":"11111111-1111-1111-1111-111111111111","slots":[
    null,null,null,null,null,null,null,null,null,null,null,null,null,null,null]}]}}
    """#

    /// One page with a moved, partly empty preset folder and an ordinary folder. The latter
    /// holds a climate key that still uses the default preset positions.
    static let v4 = #"""
    {"version":4,"board":{
    "pages":["00000000-0000-0000-0000-000000000000"],
    "normalStart":"00000000-0000-0000-0000-000000000000",
    "lockedStart":"00000000-0000-0000-0000-000000000000",
    "panels":[
    {"id":"00000000-0000-0000-0000-000000000000","slots":[
    {"tile":{"title":"에어컨","symbol":"fan.fill","colorIndex":3},"kind":"regular","visible":true,
    "action":{"ha":{"_0":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"climate.example","controlLocked":true,
    "presets":[{"entityID":"scene.example","title":"냉방","visible":true,"controlLocked":true},null,
    {"entityID":"script.example","title":"제습","visible":true,"controlLocked":false},null,null,null],
    "presetPositions":[14,2,9,6,7,8]}}}},
    null,null,
    {"tile":{"title":"침실","symbol":"folder.fill","colorIndex":2},"kind":"folder","visible":true,
    "child":"22222222-2222-2222-2222-222222222222"},
    null,null,null,
    {"tile":{"title":"버퍼","symbol":"memories","colorIndex":1},"kind":"regular","visible":true,
    "action":{"obs":{"_0":"buffer"}}},
    null,null,null,null,null,null,null]},
    {"id":"22222222-2222-2222-2222-222222222222","slots":[
    {"tile":{"title":"뒤로","symbol":"chevron.left","colorIndex":0},"kind":"back","visible":true},
    null,null,null,
    {"tile":{"title":"조명","symbol":"lightbulb.fill","colorIndex":5},"kind":"regular","visible":true,
    "action":{"ha":{"_0":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"light.bedroom","controlLocked":true,
    "presets":[null,null,null,null,null,null]}}}},
    {"tile":{"title":"침실 에어컨","symbol":"fan.fill","colorIndex":3},"kind":"regular","visible":false,
    "action":{"ha":{"_0":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"climate.bedroom","controlLocked":false,
    "presets":[null,null,null,null,null,{"entityID":"scene.sleep","title":"취침","visible":false,"controlLocked":false}]}}}},
    null,null,null,null,null,null,null,null,null]}]}}
    """#

    /// The v2 board plus the three OBS actions that required v3, in slots 7 to 9.
    static let v3 = #"""
    {"version":3,"board":{
    "pages":["00000000-0000-0000-0000-000000000000","11111111-1111-1111-1111-111111111111"],
    "normalStart":"11111111-1111-1111-1111-111111111111",
    "lockedStart":"00000000-0000-0000-0000-000000000000",
    "panels":[
    {"id":"00000000-0000-0000-0000-000000000000","slots":[
    {"tile":{"title":"에어컨","symbol":"fan.fill","colorIndex":3},"kind":"regular","visible":true,
    "action":{"ha":{"_0":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"climate.example","controlLocked":true,
    "presets":[{"entityID":"scene.example","title":"냉방","visible":true,"controlLocked":true},null,null,null,null,null],
    "presetPositions":[14,2,3,6,7,8]}}}},
    {"tile":{"title":"음소거","symbol":"mic.slash.fill","colorIndex":0},"kind":"regular","visible":true,
    "action":{"discord":{"_0":{"action":"mute","muteWhileLocked":true}}}},
    {"tile":{"title":"OBS","symbol":"video","colorIndex":1},"kind":"regular","visible":false,
    "action":{"obs":{"_0":"launch"}}},
    {"tile":{"title":"폴더","symbol":"folder.fill","colorIndex":2},"kind":"folder","visible":false,
    "child":"22222222-2222-2222-2222-222222222222"},
    null,null,null,
    {"tile":{"title":"버퍼","symbol":"memories","colorIndex":1},"kind":"regular","visible":true,
    "action":{"obs":{"_0":"buffer"}}},
    {"tile":{"title":"리플레이 저장","symbol":"square.and.arrow.down.fill","colorIndex":4},"kind":"regular","visible":false,
    "action":{"obs":{"_0":"saveReplay"}}},
    {"tile":{"title":"녹화","symbol":"record.circle","colorIndex":1},"kind":"regular","visible":false,
    "action":{"obs":{"_0":"record"}}},
    null,null,null,
    {"tile":{"title":"다음","symbol":"chevron.right","colorIndex":0},"kind":"next","visible":true},
    {"tile":{"title":"이전","symbol":"chevron.left","colorIndex":0},"kind":"previous","visible":true}]},
    {"id":"22222222-2222-2222-2222-222222222222","slots":[
    {"tile":{"title":"뒤로","symbol":"chevron.left","colorIndex":0},"kind":"back","visible":true},
    null,null,null,null,null,null,null,null,null,null,null,null,null,null]},
    {"id":"11111111-1111-1111-1111-111111111111","slots":[
    null,null,null,null,null,null,null,null,null,null,null,null,null,null,null]}]}}
    """#
}
