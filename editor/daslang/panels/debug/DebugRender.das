options gen2
options relaxed_assign = false

module DebugRender shared public

struct DebugLine{
    start : float3
    color : uint8[4]
    end : float3
    // 0 keeps the pass-wide thickness; a positive value overrides it for this line only.
    width : float
}

var DebugLines : array<DebugLine>

enum Color {
    Red,
    Blue,
    Yellow,
    Black,
    White,
    Green,
    Grey,
    LightGrey,
    Orange
}

def GetColor(color : Color) : uint8[4]{
    if (color == Color.Red){
        return fixed_array(255u8, 0u8, 0u8, 255u8)
    } elif (color == Color.Blue){
        return fixed_array(0u8, 0u8, 255u8, 255u8)
    } elif (color == Color.Yellow) {
        return fixed_array(255u8, 255u8, 0u8, 255u8)
    } elif (color == Color.Green) {
        return fixed_array(0u8, 255u8, 0u8, 255u8)
    } elif (color == Color.Grey) {
        return fixed_array(100u8, 100u8, 100u8, 255u8)
    } elif (color == Color.LightGrey) {
        return fixed_array(175u8, 175u8, 180u8, 255u8)
    } elif (color == Color.Orange) {
        return fixed_array(255u8, 150u8, 40u8, 255u8)
    }
    return fixed_array(255u8, 255u8, 255u8, 255u8);
}

def AddLine(start, end : float3; color : Color; width : float = 0.0f){
    DebugLines |> emplace(DebugLine(start = start, end = end, color = GetColor(color), width = width))
}

[export]
def GetDebugLines : array<DebugLine> ? {
    return unsafe(addr(DebugLines));
}

[export]
def ClearDebugLines{
    DebugLines.clear()
}
