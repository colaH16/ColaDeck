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

    static let shared = "33333333-3333-3333-3333-333333333333"
    static let unused = "44444444-4444-4444-4444-444444444444"
    static let multi = "55555555-5555-5555-5555-555555555555"

    /// A v5 file with every optional part of a board, page, folder and key, already in canonical form. Page `first` is the locked start.
    /// `child` holds climate presets, both pages open `shared`, and no key opens `unused`.
    /// Page `second` has nothing visible.
    static let v5 = #"""
    {"version":5,"board":{
    "pages":["00000000-0000-0000-0000-000000000000","11111111-1111-1111-1111-111111111111"],
    "normalStart":"11111111-1111-1111-1111-111111111111",
    "lockedStart":"00000000-0000-0000-0000-000000000000",
    "usesCommonTiming":true,
    "timing":{"recognition":40,"cancellation":120,"cancellationEnabled":false},
    "panels":[
    {"id":"00000000-0000-0000-0000-000000000000","slots":[
    {"tile":{"title":"에어컨","symbol":"fan.fill","colorIndex":3},"kind":"regular","visible":true,"suppressDefaultLong":false,
    "action":{"ha":{"_0":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"climate.example","controlLocked":true,
    "presets":[null,null,null,null,null,null]}}},
    "longAction":{"folder":{"_0":"22222222-2222-2222-2222-222222222222"}}},
    {"tile":{"title":"음소거","symbol":"mic.slash.fill","colorIndex":0,"subtitle":"둘째"},"kind":"regular","visible":true,
    "suppressDefaultLong":false,"cancelOverride":false,
    "action":{"discord":{"_0":{"action":"mute","muteWhileLocked":true}}},
    "serviceDisplay":"microphone","serviceLocked":true,"showStatus":false},
    {"tile":{"title":"사용량","symbol":"chart.bar.fill","colorIndex":2},"kind":"regular","visible":true,"suppressDefaultLong":false,
    "action":{"quota":{"_0":{"target":"codex","allowLocked":true}}}},
    {"tile":{"title":"공용","symbol":"folder.fill","colorIndex":2},"kind":"folder","visible":true,"suppressDefaultLong":false,
    "child":"33333333-3333-3333-3333-333333333333"},
    {"tile":{"title":"회의","symbol":"star","colorIndex":4},"kind":"regular","visible":false,"suppressDefaultLong":false,
    "action":{"multi":{"_0":"55555555-5555-5555-5555-555555555555"}},
    "display":{"kind":"temperature","serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"climate.example",
    "attribute":"current_temperature","showLocked":false}},
    {"tile":{"title":"웹","symbol":"globe","colorIndex":1},"kind":"regular","visible":false,"suppressDefaultLong":true,
    "action":{"local":{"_0":{"url":{"_0":"https://example.com/"}}}},
    "longAction":{"obs":{"_0":"record"}}},
    null,null,null,null,null,null,null,
    {"tile":{"title":"다음","symbol":"chevron.right","colorIndex":0},"kind":"next","visible":true,"suppressDefaultLong":false},
    null]},
    {"id":"22222222-2222-2222-2222-222222222222","name":"에어컨",
    "source":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"climate.example","controlLocked":false,
    "presets":[null,null,null,null,null,null]},
    "slots":[
    {"tile":{"title":"뒤로","symbol":"chevron.left","colorIndex":0},"kind":"back","visible":true,"suppressDefaultLong":false},
    {"tile":{"title":"냉방","symbol":"sparkles","colorIndex":2},"kind":"regular","visible":true,"suppressDefaultLong":false,
    "action":{"preset":{"_0":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","climateID":"climate.example",
    "item":{"entityID":"scene.example","title":"냉방","visible":true,"controlLocked":true}}}}},
    null,null,null,null,null,null,null,null,null,null,null,null,null]},
    {"id":"33333333-3333-3333-3333-333333333333","name":"공용 폴더","slots":[
    {"tile":{"title":"뒤로","symbol":"chevron.left","colorIndex":0},"kind":"back","visible":true,"suppressDefaultLong":false},
    {"tile":{"title":"조명","symbol":"lightbulb.fill","colorIndex":5},"kind":"regular","visible":true,"suppressDefaultLong":false,
    "action":{"ha":{"_0":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"light.bedroom","controlLocked":true,
    "presets":[null,null,null,null,null,null]}}}},
    null,null,null,null,null,null,null,null,null,null,null,null,null]},
    {"id":"11111111-1111-1111-1111-111111111111","slots":[
    {"tile":{"title":"숨김","symbol":"star","colorIndex":0},"kind":"regular","visible":false,"suppressDefaultLong":false,
    "action":{"folder":{"_0":"33333333-3333-3333-3333-333333333333"}}},
    null,null,null,null,null,null,null,null,null,null,null,null,null,null]},
    {"id":"44444444-4444-4444-4444-444444444444","name":"보관","slots":[
    {"tile":{"title":"뒤로","symbol":"chevron.left","colorIndex":0},"kind":"back","visible":true,"suppressDefaultLong":false},
    null,null,null,null,null,null,null,null,null,null,null,null,null,null]}],
    "multis":[{"id":"55555555-5555-5555-5555-555555555555","name":"회의","steps":[
    {"id":"66666666-6666-6666-6666-666666666666","command":{"delay":{"_0":5}},"continueOnFailure":false},
    {"id":"77777777-7777-7777-7777-777777777777","command":{"folder":{"_0":"33333333-3333-3333-3333-333333333333"}},
    "continueOnFailure":true}]}]}}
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
