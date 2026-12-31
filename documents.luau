-- Text attachments stay local until the next question. Filter the whole
-- document before slicing, including key blocks spanning a range boundary.
local remote = require("./remote")
local t = require("./i18n")
local M = {}
local MAX_BYTES, MAX_ROWS, PAGE, BUDGET = 262144, 5000, 120, 11000

local function document(name, text)
    if type(text)~="string" or #text>MAX_BYTES or text:find("%z") or not utf8.len(text)
        or not text:find("%S") then return nil,"ui_file_error" end
    local rows={}
    for line in (text:gsub("\r\n?","\n"):gsub("\n$","").."\n"):gmatch("(.-)\n") do
        if #rows==MAX_ROWS then return nil,"ui_file_error" end
        table.insert(rows,line)
    end
    local safe=remote.context(rows,"",MAX_ROWS,MAX_BYTES*4,true)
    rows={}
    for line in (safe.."\n"):gmatch("(.-)\n") do table.insert(rows,line) end
    name=remote.context({name},"",1,256,true)
    if #name>100 or name=="" then name=t("ui_files") end
    local first,bytes=#rows,0
    for i=#rows,math.max(1,#rows-PAGE+1),-1 do
        if bytes+#rows[i]+1>BUDGET then break end
        first,bytes=i,bytes+#rows[i]+1
    end
    return {name=name,first=first,last=#rows,lines=rows}
end

-- Bounded LCS on the two visible ranges only. Keep line numbers in the
-- output so a changed value can be located without exposing either path.
local function difference(a,b)
    local x,y=a.lines,b.lines
    local matrix={[a.last+1]={}}
    for i=a.last,a.first,-1 do
        local row,below={},matrix[i+1]
        for j=b.last,b.first,-1 do
            row[j]=x[i]==y[j] and 1+(below[j+1] or 0) or math.max(below[j] or 0,row[j+1] or 0)
        end
        matrix[i]=row
    end
    local i,j,out=a.first,b.first,{}
    while i<=a.last or j<=b.last do
        if i<=a.last and j<=b.last and x[i]==y[j] then i,j=i+1,j+1
        elseif i<=a.last and (j>b.last or (matrix[i+1][j] or 0)>=(matrix[i][j+1] or 0)) then
            table.insert(out,"- "..i.."  "..x[i]);i=i+1
        else
            table.insert(out,"+ "..j.."  "..y[j]);j=j+1
        end
    end
    return #out>0 and table.concat(out,"\n") or t("ui_file_same")
end

local function compose(deck)
    local names,parts={},{}
    local clipped=false
    for i,doc in ipairs(deck.docs) do
        local heading=doc.name.."  "..doc.first.."–"..doc.last.." / "..#doc.lines
        table.insert(names,heading)
        table.insert(parts,"["..i.."] "..heading)
        if doc.first>1 or doc.last<#doc.lines then clipped=true end
        if not deck.compare then table.insert(parts,table.concat(doc.lines,"\n",doc.first,doc.last)) end
    end
    if deck.compare then table.insert(parts,difference(deck.docs[1],deck.docs[2])) end
    local text=table.concat(parts,"\n")
    local _,n=text:gsub("\n","")
    return {kind="files",readOnly=true,text=text,names=names,compare=deck.compare,
        count=n+1,clipped=clipped}
end

function M.change(s,op,value,fs)
    local deck=s.documents
    if not deck or s.attachment~=deck.snapshot then deck={docs={}} end
    local docs=deck.docs
    if op=="file" or op=="paste" then
        if #docs>=2 then return nil,"ui_file_full" end
        local name=t("ui_file_paste")
        if op=="file" then
            local path=remote.trim(value):gsub('^"(.*)"$','%1'):gsub("^'(.*)'$","%1")
            if not (path:sub(1,1)=="/" or path:match("^%a:[/\\]")) or path:find("%c") then return nil,"ui_file_help" end
            name=path:match("([^/\\]+)$") or name
            local ok,content=pcall(fs.read,path,MAX_BYTES)
            if not ok then return nil,"ui_file_error" end
            value=content
        end
        local doc,err=document(name,value)
        if not doc then return nil,err end
        table.insert(docs,doc)
    elseif op=="range" then
        local index,lo,hi=value:match("^(%d)%s+(%d+)%s*%-%s*(%d+)$")
        local doc=docs[tonumber(index)]
        lo,hi=tonumber(lo),tonumber(hi)
        if not doc or lo<1 or hi<lo or hi>#doc.lines or hi-lo>=PAGE
            or #table.concat(doc.lines,"\n",lo,hi)>BUDGET then return nil,"ui_file_range_help" end
        doc.first,doc.last=lo,hi
    elseif op=="diff" and #docs==2 then deck.compare=not deck.compare
    elseif op=="drop" and docs[tonumber(value)] then
        table.remove(docs,tonumber(value))
        deck.compare=false
    else return nil,"ui_file_help" end
    if #docs==0 then s.documents=nil;return {kind="none"} end
    deck.snapshot=compose(deck)
    s.documents=deck
    return deck.snapshot
end
return M
