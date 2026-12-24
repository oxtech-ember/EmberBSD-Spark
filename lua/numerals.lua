-- Write the numbers of a Russian text and the units after them as words, for a
-- voice that cannot read digits.
local Numerals = {}

local ones = {"один", "два", "три", "четыре", "пять", "шесть", "семь", "восемь", "девять", "десять", "одиннадцать",
    "двенадцать", "тринадцать", "четырнадцать", "пятнадцать", "шестнадцать", "семнадцать", "восемнадцать", "девятнадцать"}
local tens = {"десять", "двадцать", "тридцать", "сорок", "пятьдесят", "шестьдесят", "семьдесят", "восемьдесят", "девяносто"}
local hundreds = {"сто", "двести", "триста", "четыреста", "пятьсот", "шестьсот", "семьсот", "восемьсот", "девятьсот"}
local parts = {{"десятая", "десятых"}, {"сотая", "сотых"}, {"тысячная", "тысячных"}}
-- The forms after 1, 2 and 5. A fraction takes the second one.
local units = {
    ["%"]={"процент", "процента", "процентов"}, ["°C"]={"градус", "градуса", "градусов"},
    ["°С"]={"градус", "градуса", "градусов"}, ["°"]={"градус", "градуса", "градусов"},
    ["В"]={"вольт", "вольта", "вольт"}, ["V"]={"вольт", "вольта", "вольт"},
    ["мВ"]={"милливольт", "милливольта", "милливольт"}, ["А"]={"ампер", "ампера", "ампер"},
    ["мА"]={"миллиампер", "миллиампера", "миллиампер"}, ["мА·ч"]={"миллиампер-час", "миллиампер-часа", "миллиампер-часов"},
    ["Вт"]={"ватт", "ватта", "ватт"}, ["Гц"]={"герц", "герца", "герц"}, ["МГц"]={"мегагерц", "мегагерца", "мегагерц"},
    ["ГГц"]={"гигагерц", "гигагерца", "гигагерц"}, ["КБ"]={"килобайт", "килобайта", "килобайт"},
    ["кБ"]={"килобайт", "килобайта", "килобайт"}, ["КиБ"]={"килобайт", "килобайта", "килобайт"},
    ["МБ"]={"мегабайт", "мегабайта", "мегабайт"}, ["МиБ"]={"мегабайт", "мегабайта", "мегабайт"},
    ["ГБ"]={"гигабайт", "гигабайта", "гигабайт"}, ["мин"]={"минута", "минуты", "минут", feminine=true},
    ["сек"]={"секунда", "секунды", "секунд", feminine=true}, ["мс"]={"миллисекунда", "миллисекунды", "миллисекунд", feminine=true},
    ["см"]={"сантиметр", "сантиметра", "сантиметров"}, ["мм"]={"миллиметр", "миллиметра", "миллиметров"},
    ["км"]={"километр", "километра", "километров"}, ["км/ч"]={"километр в час", "километра в час", "километров в час"},
}

local function form(number)
    local two, one = number % 100, number % 10
    return one == 1 and two ~= 11 and 1 or one >= 2 and one <= 4 and (two < 12 or two > 14) and 2 or 3
end

local function spell(number, feminine)
    if number == 0 then return "ноль" end
    local words = {}
    local function group(value, female)
        if value >= 100 then words[#words + 1] = hundreds[value // 100] end
        value = value % 100
        if value >= 20 then words[#words + 1] = tens[value // 10]; value = value % 10 end
        if value > 0 then
            words[#words + 1] = female and (value == 1 and "одна" or value == 2 and "две") or ones[value]
        end
    end
    for _, scale in ipairs{{1000000000, "миллиард", "миллиарда", "миллиардов"}, {1000000, "миллион", "миллиона", "миллионов"},
        {1000, "тысяча", "тысячи", "тысяч", female=true}} do
        local count = number // scale[1] % 1000
        if count > 0 then
            group(count, scale.female)
            words[#words + 1] = scale[1 + form(count)]
        end
    end
    group(number % 1000, feminine)
    return table.concat(words, " ")
end

-- A long number or one with a zero in front is not a quantity.
local function digits(text)
    return (text:gsub("%d", function(digit) return (digit == "0" and "ноль" or ones[tonumber(digit)]) .. " " end):sub(1, -2))
end

local function letter(byte) return byte and (byte >= 128 or string.char(byte):find("%w")) and true or false end

local function find_unit(text, at)
    local first = text:match("^ ?()", at)
    local best, last
    for name in pairs(units) do
        if text:sub(first, first + #name - 1) == name and (not best or #name > #best) then
            -- "В" is not the first letter of a word.
            if name == "%" or name:sub(1, 2) == "°" or not letter(text:byte(first + #name)) then best, last = name, first + #name end
        end
    end
    return best and units[best], last
end

function Numerals.russian(text)
    -- "1 718 744" is one number, and "12:05" is two words.
    text = text:gsub("\u{a0}", " "):gsub("\u{202f}", " ")
    text = text:gsub("()%f[%d](%d%d?%d?%f[ ][ %d]+)", function(at, group)
        if at > 1 and text:find("^[.,:]", at - 1) then return end
        local number, rest = group:match("^(%d+)([ %d]-)( *)$")
        return rest:find("^ %d%d%d") and (rest:gsub(" %d%d%d%f[%D]", "")) == "" and
            number .. rest:gsub(" ", "") .. group:match(" *$") or nil
    end)
    text = text:gsub("(%d):%f[%d]", "%1 ")
    local out, at = {}, 1
    while true do
        local first, last = text:find("%d+", at)
        if not first then break end
        local before, whole = text:sub(at, first - 1), text:sub(first, last)
        -- Keep the digits of "1.2.3" and of "24.12.2026" apart.
        local fraction = not text:find("^%d[.,]", first - 2) and text:match("^[.,](%d+)", last + 1)
        if fraction and text:find("^[.,]%d", last + 2 + #fraction) then fraction = nil end
        local start = before:match("()%-$") or before:match("()−$")
        local previous = start and (start > 1 and before:sub(start - 1, start - 1) or #out == 0 and " " or "")
        if start and previous:find("[%s(]") then before = before:sub(1, start - 1) .. "минус " end
        if letter(before:byte(-1)) then before = before .. " " end
        if before == "." and #out > 0 then before = " " end
        out[#out + 1] = before
        at = last + 1
        local number, words = tonumber(whole), nil
        if fraction then
            at = at + 1 + #fraction
            fraction = fraction:gsub("0+$", "")
            if fraction == "" then fraction = nil end
        end
        local simple = #whole <= 12 and (whole == "0" or whole:sub(1, 1) ~= "0")
        local unit, after = find_unit(text, at)
        if fraction then
            words = simple and spell(number, true) or digits(whole)
            if #fraction <= 3 then
                local value = tonumber(fraction)
                words = words .. (simple and form(number) == 1 and " целая " or " целых ") .. spell(value, true) .. " " ..
                    parts[#fraction][form(value) == 1 and 1 or 2]
            else
                words = words .. " и " .. digits(fraction)
            end
        else
            words = simple and spell(number, unit and unit.feminine) or digits(whole)
        end
        if unit then
            words = words .. " " .. unit[fraction and 2 or simple and form(number) or 3]
            at = after
        end
        out[#out + 1] = words
        if letter(text:byte(at)) then out[#out + 1] = " " end
    end
    out[#out + 1] = text:sub(at)
    return table.concat(out)
end

return Numerals
