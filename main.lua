-- 奥迪音乐 main.lua
-- API 19 起步。搜索页是覆盖全屏的独立页面；搜索历史使用 SharedPreferences 持久化。
require "import"
import "android.app.*"
import "android.os.*"
import "android.widget.*"
import "android.view.*"
import "android.content.*"
import "android.provider.MediaStore"
import "android.media.MediaPlayer"
import "android.Manifest"
import "android.content.pm.PackageManager"
import "android.view.inputmethod.InputMethodManager"
import "java.net.URL"
import "java.net.URLEncoder"
import "java.io.BufferedReader"
import "java.io.InputStreamReader"
import "java.lang.StringBuilder"
import "org.json.JSONObject"
import "org.json.JSONArray"
import "java.io.File"
import "java.io.FileOutputStream"
import "java.io.InputStream"
import "java.net.HttpURLConnection"
import "android.text.Html"

-- 播放模式（全局，供布局 onClick 在 loadlayout 时引用）
playMode = "loop"
function doCyclePlayMode()
  if playMode=="order" then playMode="loop"
  elseif playMode=="loop" then playMode="single"
  else playMode="order" end
  local label = playMode=="order" and "顺序" or playMode=="loop" and "循环" or "单曲"
  if btn_play_mode then btn_play_mode.setText(label) end
  Toast.makeText(activity, "播放模式："..label, Toast.LENGTH_SHORT).show()
end

pcall(function() activity.getWindow().requestFeature(Window.FEATURE_NO_TITLE) end)
activity.setContentView(loadlayout("layout"))
activity.setTitle("奥迪音乐")
if Build.VERSION.SDK_INT>=21 then pcall(function() activity.getWindow().setStatusBarColor(0xff101216) end) end

local prefs=activity.getSharedPreferences("aodi_music",Context.MODE_PRIVATE)
local localSongs, favorites, history, searchHistory, results = {},{},{},{},{}
local currentList, currentIndex, currentSong = {},1,nil
local mp, prepared, playing, seeking = nil,false,false,false
local page="home"
local handler=Handler(Looper.getMainLooper())
local progressRunnable=nil
local lyricData={}
local generation=0
local RED=0xffe60026

local function toast(s) Toast.makeText(activity,tostring(s),Toast.LENGTH_SHORT).show() end
local function text(v) if v==nil or tostring(v)=="" then return "--" end return tostring(v) end
local function fmt(ms)
  local n=math.max(0,tonumber(ms) or 0)
  local sec=math.floor(n/1000)
  return string.format("%02d:%02d",math.floor(sec/60),sec%60)
end
local function encode(s) return tostring(URLEncoder.encode(tostring(s),"UTF-8")) end

local function loadStrings(key)
  local out={}
  pcall(function()
    local a=JSONArray(prefs.getString(key,"[]"))
    for i=0,a.length()-1 do out[#out+1]=tostring(a.optString(i,"")) end
  end)
  return out
end
local function saveStrings(key,t)
  local a=JSONArray()
  for i=1,#t do a.put(t[i]) end
  prefs.edit().putString(key,a.toString()).apply()
end
local function saveSongs(key,t)
  local a=JSONArray()
  for i=1,#t do
    local s=t[i]; local o=JSONObject()
    o.put("id",tonumber(s.id) or 0); o.put("name",text(s.name)); o.put("artist",text(s.artist))
    o.put("album",text(s.album)); o.put("path",text(s.path)); o.put("duration",tonumber(s.duration) or 0)
    o.put("isLocal",s.isLocal==true); a.put(o)
  end
  prefs.edit().putString(key,a.toString()).apply()
end
local function loadSongs(key)
  local out={}
  pcall(function()
    local a=JSONArray(prefs.getString(key,"[]"))
    for i=0,a.length()-1 do
      local o=a.optJSONObject(i)
      if o then out[#out+1]={id=o.optLong("id",0),name=o.optString("name","未知歌曲"),
          artist=o.optString("artist","未知歌手"),album=o.optString("album",""),
          path=o.optString("path",""),duration=o.optLong("duration",0),isLocal=o.optBoolean("isLocal",false)} end
    end
  end)
  return out
end
local listItemLayout={
  TextView,
  id="text1",
  layout_width="fill",
  layout_height="wrap",
  textColor=0xfff2f4f6,
  textSize="16sp",
  singleLine=true,
  paddingLeft="52dp",
  paddingRight="52dp",
  paddingTop="30dp",
  paddingBottom="30dp",
}
local function render(list,view)
  local data={}
  for i=1,#list do data[i]={text1=text(list[i].name).."  -  "..text(list[i].artist)} end
  view.setAdapter(LuaAdapter(activity, data, listItemLayout))
end
local function setIcon(btn, name)
  pcall(function() btn.setImageBitmap(loadbitmap("res/"..name..".png")) end)
end
local function updateMini()
  mini_title.setText(currentSong and text(currentSong.name) or "尚未播放歌曲")
  mini_artist.setText(currentSong and text(currentSong.artist) or "点击歌曲开始播放")
  player_title.setText(currentSong and text(currentSong.name) or "尚未播放歌曲")
  player_artist.setText(currentSong and text(currentSong.artist) or "--")
  setIcon(btn_mini_play, playing and "ic_pause" or "ic_play")
  setIcon(btn_player_play, playing and "ic_pause" or "ic_play")
end
local function stopProgress()
  if progressRunnable then handler.removeCallbacks(progressRunnable); progressRunnable=nil end
end
local function releasePlayer()
  stopProgress()
  if mp then pcall(function() if mp.isPlaying() then mp.stop() end; mp.reset(); mp.release() end) end
  mp=nil; prepared=false; playing=false; updateMini()
end
local function httpGet(url,callback)
  Thread(Runnable({run=function()
      local body=nil
      pcall(function()
        local c=URL(url).openConnection()
        c.setConnectTimeout(12000); c.setReadTimeout(12000)
        c.setRequestProperty("User-Agent","Mozilla/5.0"); c.connect()
        local r=BufferedReader(InputStreamReader(c.getInputStream(),"UTF-8"))
        local b=StringBuilder(); local line=r.readLine()
        while line do b.append(line); b.append("\n"); line=r.readLine() end
        r.close(); c.disconnect(); body=tostring(b.toString())
      end)
      activity.runOnUiThread(Runnable({run=function() callback(body) end}))
    end})).start()
end

-- ==================== 下载模块 ====================
local DL_ROOT="/sdcard/Download/aodeimusic"
local DL_MUSIC=DL_ROOT.."/下载的音乐"
local downloadTasks={}   -- 任务列表
local dlRunning=false    -- 是否有任务正在跑
local dlSeq=0            -- 任务自增 id

local function ensureDirs()
  pcall(function()
    File(DL_ROOT).mkdirs()
    File(DL_MUSIC).mkdirs()
  end)
end
local function safeName(s)
  local n=tostring(s or "未知歌曲")
  n=n:gsub("[/\\:%*%?\"<>|]","_")
  n=n:gsub("^%s+",""):gsub("%s+$","")
  if n=="" then n="未知歌曲" end
  if #n>60 then n=n:sub(1,60) end
  return n
end
local function fileExists(p)
  local r=false
  pcall(function() local f=File(p); r=f.exists() and f.length()>0 end)
  return r
end
-- 下载单首：带进度和速度回调
local function downloadOne(song,task,onProgress,onDone)
  local url="https://music.163.com/song/media/outer/url?id="..tostring(song.id)..".mp3"
  local fileName=safeName(song.name).." - "..safeName(song.artist)..".mp3"
  local target=DL_MUSIC.."/"..fileName
  if fileExists(target) then
    onDone(true,target,"已存在")
    return
  end
  local ok,err=pcall(function()
    -- 手动跟随重定向，拿到最终音频地址（HTTPS→HTTP 跨协议跳转 HttpURLConnection 不会自动跟）
    local finalUrl=url
    local resolved=false
    for i=1,6 do
      local c=URL(finalUrl).openConnection()
      c.setInstanceFollowRedirects(false)
      c.setConnectTimeout(15000)
      c.setRequestProperty("User-Agent","Mozilla/5.0 (Linux; Android) AppleWebKit/537.36")
      c.connect()
      local code=c.getResponseCode()
      if code==301 or code==302 or code==307 or code==308 then
        local loc=c.getHeaderField("Location")
        c.disconnect()
        if not loc then error("重定向缺少Location") end
        finalUrl=loc
      elseif code==200 then
        resolved=true
        c.disconnect()
        break
      else
        c.disconnect()
        error("HTTP "..tostring(code))
      end
    end
    if not resolved then error("重定向次数过多") end
    local conn=URL(finalUrl).openConnection()
    conn.setInstanceFollowRedirects(false)
    conn.setConnectTimeout(15000)
    conn.setReadTimeout(30000)
    conn.setRequestProperty("User-Agent","Mozilla/5.0 (Linux; Android) AppleWebKit/537.36")
    conn.connect()
    local total=conn.getContentLength()
    local code=conn.getResponseCode()
    if code~=200 then error("HTTP "..tostring(code)) end
    local ins=conn.getInputStream()
    local fos=FileOutputStream(target)
    local buf=byte[8192]
    local read,downloaded=0,0
    local lastTick=System.currentTimeMillis()
    local lastBytes=0
    while true do
      read=ins.read(buf)
      if read<=0 then break end
      fos.write(buf,0,read)
      downloaded=downloaded+read
      local now=System.currentTimeMillis()
      if now-lastTick>=400 then
        local speed=(downloaded-lastBytes)/((now-lastTick)/1000.0)
        onProgress(downloaded,total,speed)
        lastTick=now; lastBytes=downloaded
      end
      task.canceled=task.canceled or false
      if task.canceled then error("已取消") end
    end
    fos.flush(); fos.close(); ins.close(); conn.disconnect()
    if total>0 and downloaded<total then error("下载不完整") end
  end)
  if ok then
    onDone(true,target,nil)
  else
    pcall(function() File(target).delete() end)
    onDone(false,nil,tostring(err))
  end
end
local function fmtSize(b)
  b=tonumber(b) or 0
  if b>=1048576 then return string.format("%.1fMB",b/1048576) end
  if b>=1024 then return string.format("%.0fKB",b/1024) end
  return b.."B"
end
local function fmtSpeed(bps)
  bps=tonumber(bps) or 0
  if bps>=1048576 then return string.format("%.1fMB/s",bps/1048576) end
  if bps>=1024 then return string.format("%.0fKB/s",bps/1024) end
  return bps.."B/s"
end
-- 加入下载队列
local function addDownload(song)
  if not song or song.isLocal then toast("本地歌曲无需下载"); return end
  if not song.id then toast("无效歌曲"); return end
  ensureDirs()
  dlSeq=dlSeq+1
  local task={id=dlSeq,song=song,status="等待中",progress=0,total=0,speed=0,msg="",canceled=false}
  downloadTasks[#downloadTasks+1]=task
  toast("已加入下载队列："..text(song.name))
  return task
end
-- 未完成任务时启动下载循环
local function startDownloadQueue(onUpdate)
  if dlRunning then return end
  dlRunning=true
  Thread(Runnable({run=function()
      while true do
        local task=nil
        for i=1,#downloadTasks do
          if downloadTasks[i].status=="等待中" then task=downloadTasks[i]; break end
        end
        if not task then break end
        task.status="下载中"
        activity.runOnUiThread(Runnable({run=function() if onUpdate then onUpdate() end end}))
        downloadOne(task.song,task,
          function(done,total,speed)
            task.progress=done; task.total=total; task.speed=speed
            if total>0 then task.percent=math.floor(done*100/total) else task.percent=0 end
            activity.runOnUiThread(Runnable({run=function() if onUpdate then onUpdate() end end}))
          end,
          function(ok,path,err)
            if ok then
              task.status="已完成"; task.path=path
              pcall(function() if path then task.total=File(path).length() end end)
            elseif task.canceled then task.status="已取消"
            else task.status="失败"; task.msg=tostring(err) end
            activity.runOnUiThread(Runnable({run=function() if onUpdate then onUpdate() end end}))
          end)
      end
      dlRunning=false
      activity.runOnUiThread(Runnable({run=function() if onUpdate then onUpdate() end end}))
    end})).start()
end
-- 重试失败任务
local function retryDownload(task)
  if not task then return end
  task.status="等待中"; task.progress=0; task.total=0; task.speed=0; task.msg=""; task.canceled=false
end
-- ==================== 下载模块结束 ====================

local function parseLrc(raw)
  local out={}
  if raw then
    for line in tostring(raw):gmatch("[^\r\n]+") do
      local m,s,f,ly=line:match("%[(%d+):(%d+)%.(%d+)%](.*)")
      if m then
        local ms=tonumber(f) or 0
        if #f==1 then ms=ms*100 elseif #f==2 then ms=ms*10 end
        out[#out+1]={time=tonumber(m)*60000+tonumber(s)*1000+ms,text=ly}
      end
    end
  end
  table.sort(out,function(a,b) return a.time<b.time end)
  if #out==0 then out[1]={time=0,text="暂无歌词"} end
  return out
end
local function updateLyric()
  if not mp or not prepared then return end
  local pos=0; pcall(function() pos=mp.getCurrentPosition() end)
  local idx=1
  for i=1,#lyricData do if pos>=lyricData[i].time then idx=i else break end end
  local lines={}
  for i=idx-1, idx+1 do
    if i>=1 and i<=#lyricData then
      local t=lyricData[i].text
      if i==idx then
        lines[#lines+1]='<font color="#e60026"><b>'..t..'</b></font>'
      else
        lines[#lines+1]='<font color="#8b93a1">'..t..'</font>'
      end
    end
  end
  local html=table.concat(lines, '<br/>')
  pcall(function() player_lyric.setText(Html.fromHtml(html)) end)
end
local function fetchLyric(song)
  lyricData={{time=0,text="正在加载歌词…"}}
  player_lyric.setText("正在加载歌词…")
  if not song or song.isLocal or not song.id then
    lyricData={{time=0,text="本地歌曲暂无在线歌词"}}; player_lyric.setText(lyricData[1].text); return
  end
  httpGet("https://music.163.com/api/song/lyric?id="..song.id.."&lv=1&kv=1&tv=-1",function(raw)
    if currentSong~=song then return end
    local lyric=nil
    pcall(function() local j=JSONObject(raw); local l=j.optJSONObject("lrc"); if l then lyric=l.optString("lyric","") end end)
    lyricData=parseLrc(lyric); updateLyric()
  end)
end
local function addHistory(song)
  if song and not song.isLocal then
    for i=#history,1,-1 do if tonumber(history[i].id)==tonumber(song.id) then table.remove(history,i) end end
    table.insert(history,1,song); while #history>300 do table.remove(history) end
    saveSongs("play_history",history)
  end
end
local function isFav(song)
  if not song then return false end
  for i=1,#favorites do
    if (song.isLocal and favorites[i].path==song.path) or (not song.isLocal and tonumber(favorites[i].id)==tonumber(song.id)) then return true end
  end
  return false
end
local function updateFav() setIcon(btn_player_favorite, isFav(currentSong) and "ic_favorite" or "ic_favorite_off") end
local function progressStart()
  stopProgress()
  progressRunnable=Runnable({run=function()
      if mp and prepared and playing then
        pcall(function()
          local p=mp.getCurrentPosition(); local d=mp.getDuration()
          player_current.setText(fmt(p)); player_total.setText(fmt(d))
          if not seeking and d>0 then player_seek.setProgress(math.floor(p*100/d)) end
          updateLyric()
        end)
        handler.postDelayed(progressRunnable,500)
      end
    end})
  handler.post(progressRunnable)
end

local function styleTab(btn, active)
  if active then
    btn.setTextColor(0xffffffff)
    btn.setBackgroundColor(0xffe60026)
  else
    btn.setTextColor(0xff9aa3b0)
    btn.setBackgroundColor(0xff1a1e25)
  end
end
local function showHomeList(mode)
  if mode=="local" then currentList=localSongs; tv_list_title.setText("本地歌曲 · "..#localSongs)
   elseif mode=="favorite" then currentList=favorites; tv_list_title.setText("我的收藏 · "..#favorites)
   else currentList=history; tv_list_title.setText("播放历史 · "..#history) end
  render(currentList,song_list)
  styleTab(tab_local, mode=="local")
  styleTab(tab_favorite, mode=="favorite")
  styleTab(tab_history, mode=="history")
  btn_scan.setVisibility(mode=="local" and View.VISIBLE or View.GONE)
end

local function playSong(idx,list)
  list=list or currentList
  if not list or #list==0 then toast("歌曲列表为空"); return end
  if idx<1 then idx=#list elseif idx>#list then idx=1 end
  currentList=list; currentIndex=idx; currentSong=list[idx]
  updateMini(); updateFav(); addHistory(currentSong); fetchLyric(currentSong)
  releasePlayer()
  mp=MediaPlayer()
  mp.setOnPreparedListener(MediaPlayer.OnPreparedListener({onPrepared=function(p)
      prepared=true; p.start(); playing=true; updateMini(); progressStart()
      player_total.setText(fmt(p.getDuration()))
    end}))
  mp.setOnCompletionListener(MediaPlayer.OnCompletionListener({onCompletion=function()
      if playMode=="single" then
        pcall(function() mp.seekTo(0) end)
        playing=false; updateMini()
      elseif playMode=="order" then
        if currentIndex < #currentList then
          playSong(currentIndex+1, currentList)
        else
          playing=false; updateMini()
        end
      else
        playSong(currentIndex+1, currentList)
      end
    end}))
  mp.setOnErrorListener(MediaPlayer.OnErrorListener({onError=function(p,w,e)
      toast("播放失败，可能是音源不可用"); releasePlayer(); return true
    end}))
  local ok,err=pcall(function()
    if currentSong.isLocal then mp.setDataSource(currentSong.path)
     else mp.setDataSource("https://music.163.com/song/media/outer/url?id="..tostring(currentSong.id)..".mp3") end
    mp.prepareAsync()
  end)
  if not ok then toast("打开音频失败："..tostring(err)); releasePlayer(); return end
  page="player"; home_page.setVisibility(View.GONE); search_page.setVisibility(View.GONE); player_page.setVisibility(View.VISIBLE)
end
local function togglePlay()
  if not mp or not prepared then
    if currentSong then
      for i=1,#currentList do if currentList[i]==currentSong then playSong(i,currentList); return end end
      playSong(currentIndex,currentList)
     else toast("请先选择歌曲") end
    return
  end
  pcall(function()
    if playing then mp.pause(); playing=false; stopProgress()
     else mp.start(); playing=true; progressStart() end
    updateMini()
  end)
end
local function scanLocal()
  if Build.VERSION.SDK_INT>=23 and activity.checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE)~=PackageManager.PERMISSION_GRANTED then
    activity.requestPermissions({Manifest.permission.READ_EXTERNAL_STORAGE,Manifest.permission.WRITE_EXTERNAL_STORAGE},1001)
    toast("请允许存储权限后再次扫描"); return
  end
  local found={}
  pcall(function()
    local uri=MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
    local cols={MediaStore.Audio.Media._ID,MediaStore.Audio.Media.TITLE,MediaStore.Audio.Media.ARTIST,
      MediaStore.Audio.Media.ALBUM,MediaStore.Audio.Media.DATA,MediaStore.Audio.Media.DURATION}
    local c=activity.getContentResolver().query(uri,cols,MediaStore.Audio.Media.IS_MUSIC.."!=0",nil,MediaStore.Audio.Media.TITLE.." ASC")
    if c then
      local a=c.getColumnIndex(MediaStore.Audio.Media._ID); local n=c.getColumnIndex(MediaStore.Audio.Media.TITLE)
      local ar=c.getColumnIndex(MediaStore.Audio.Media.ARTIST); local al=c.getColumnIndex(MediaStore.Audio.Media.ALBUM)
      local p=c.getColumnIndex(MediaStore.Audio.Media.DATA); local d=c.getColumnIndex(MediaStore.Audio.Media.DURATION)
      while c.moveToNext() do
        local path=c.getString(p)
        if path then found[#found+1]={id=c.getLong(a),name=c.getString(n),artist=c.getString(ar),album=c.getString(al),path=path,duration=c.getLong(d),isLocal=true} end
      end
      c.close()
    end
  end)
  localSongs=found; saveSongs("local_songs",localSongs); showHomeList("local")
  toast("扫描完成，找到 "..#found.." 首歌曲")
end

local function refreshSearchHistory()
  local data={}; for i=1,#searchHistory do data[i]={text1=searchHistory[i]} end
  search_history_list.setAdapter(LuaAdapter(activity, data, listItemLayout))
end
local function addSearchHistory(term)
  if not term or term=="" then return end
  for i=#searchHistory,1,-1 do if searchHistory[i]==term then table.remove(searchHistory,i) end end
  table.insert(searchHistory,1,term); while #searchHistory>30 do table.remove(searchHistory) end
  saveStrings("search_history",searchHistory); refreshSearchHistory()
end
local function doSearch(term)
  term=tostring(term or ""):gsub("^%s+",""):gsub("%s+$","")
  if term=="" then toast("请输入歌曲名或歌手名"); return end
  addSearchHistory(term); generation=generation+1; local seq=generation
  search_result_title.setText("正在搜索："..term); results={}; render(results,search_result_list)
  local url="https://music.163.com/api/search/get/web?s="..encode(term).."&type=1&offset=0&total=true&limit=30"
  httpGet(url,function(raw)
    if seq~=generation then return end
    local found={}
    pcall(function()
      local j=JSONObject(raw); local r=j.optJSONObject("result"); local arr=r and r.optJSONArray("songs")
      if arr then
        for i=0,arr.length()-1 do
          local s=arr.optJSONObject(i); local artists={}; local aa=s.optJSONArray("artists")
          if aa then for k=0,aa.length()-1 do artists[#artists+1]=aa.optJSONObject(k).optString("name","") end end
          local album=s.optJSONObject("album")
          found[#found+1]={id=s.optLong("id",0),name=s.optString("name","未知歌曲"),
            artist=table.concat(artists," / "),album=album and album.optString("name","") or "",isLocal=false}
        end
      end
    end)
    results=found; search_result_title.setText(#found>0 and ("搜索结果："..#found.." 首") or "无结果，或网络接口暂不可用")
    render(results,search_result_list)
  end)
end
local function openSearch()
  page="search"; home_page.setVisibility(View.GONE); player_page.setVisibility(View.GONE); search_page.setVisibility(View.VISIBLE)
  search_input.setText(""); results={}; render(results,search_result_list); search_result_title.setText("搜索结果")
  refreshSearchHistory()
end
local function closeSearch()
  page="home"; search_page.setVisibility(View.GONE); player_page.setVisibility(View.GONE); home_page.setVisibility(View.VISIBLE)
  pcall(function() local im=activity.getSystemService(Context.INPUT_METHOD_SERVICE); im.hideSoftInputFromWindow(search_input.getWindowToken(),0) end)
end
local function toggleFavorite()
  if not currentSong then toast("请先选择歌曲"); return end
  if isFav(currentSong) then
    for i=#favorites,1,-1 do
      if (currentSong.isLocal and favorites[i].path==currentSong.path) or (not currentSong.isLocal and tonumber(favorites[i].id)==tonumber(currentSong.id)) then table.remove(favorites,i) end
    end
    toast("已取消收藏")
   else favorites[#favorites+1]=currentSong; toast("已添加收藏") end
  saveSongs("favorites",favorites); updateFav()
  if currentList==favorites then showHomeList("favorite") end
end

-- 更新播放模式按钮文字
function updatePlayMode()
  local label = playMode=="order" and "顺序" or playMode=="loop" and "循环" or "单曲"
  if btn_play_mode then btn_play_mode.setText(label) end
end

-- 下载列表渲染
local downloadItemLayout={
  TextView,
  id="dl_text",
  textColor=0xffffffff,
  textSize="14sp",
  layout_width="fill",
  layout_height="wrap",
  paddingLeft="16dp",
  paddingRight="16dp",
  paddingTop="12dp",
  paddingBottom="12dp"
}
local function renderDownloadList()
  if #downloadTasks==0 then
    tv_download_tip.setVisibility(View.VISIBLE)
    download_list.setVisibility(View.GONE)
    return
  end
  tv_download_tip.setVisibility(View.GONE)
  download_list.setVisibility(View.VISIBLE)
  local data={}
  for i=1,#downloadTasks do
    local t=downloadTasks[i]
    local st=t.status
    if st=="下载中" then
      if (t.total or 0)>0 then
        st="下载中 "..(t.percent or 0).."% · "..fmtSpeed(t.speed)
      else
        st="下载中 "..fmtSize(t.progress or 0).." · "..fmtSpeed(t.speed)
      end
    elseif st=="已完成" then
      st="已完成 · "..fmtSize(t.total)
    elseif st=="失败" then
      st="失败 · 点击重试"..(t.msg and ("（"..t.msg.."）") or "")
    elseif st=="已取消" then
      st="已取消"
    end
    data[i]={dl_text=text(t.song.name).." - "..text(t.song.artist).."\n"..st}
  end
  download_list.setAdapter(LuaAdapter(activity, data, downloadItemLayout))
end
local function openDownload()
  page="download"; home_page.setVisibility(View.GONE); search_page.setVisibility(View.GONE); player_page.setVisibility(View.GONE); download_page.setVisibility(View.VISIBLE)
  renderDownloadList()
end
local function closeDownload()
  page="home"; download_page.setVisibility(View.GONE); home_page.setVisibility(View.VISIBLE)
end
local function downloadCurrent()
  if not currentSong then toast("请先选择歌曲"); return end
  if currentSong.isLocal then toast("本地歌曲无需下载"); return end
  addDownload(currentSong)
  startDownloadQueue(renderDownloadList)
  renderDownloadList()
end

-- 事件绑定
btn_open_search.setOnClickListener(View.OnClickListener({onClick=function() openSearch() end}))
btn_search_back.setOnClickListener(View.OnClickListener({onClick=function() closeSearch() end}))
btn_search_go.setOnClickListener(View.OnClickListener({onClick=function() doSearch(tostring(search_input.getText())) end}))
search_input.setOnEditorActionListener(TextView.OnEditorActionListener({onEditorAction=function(v,a,e) doSearch(tostring(search_input.getText())); return true end}))
btn_clear_search_history.setOnClickListener(View.OnClickListener({onClick=function()
    searchHistory={}; saveStrings("search_history",searchHistory); refreshSearchHistory(); toast("搜索历史已清空")
  end}))
search_history_list.setOnItemClickListener(AdapterView.OnItemClickListener({onItemClick=function(p,v,pos,id)
    local term=searchHistory[pos+1]; if term then search_input.setText(term); doSearch(term) end
  end}))
search_result_list.setOnItemClickListener(AdapterView.OnItemClickListener({onItemClick=function(p,v,pos,id)
    if results[pos+1] then playSong(pos+1,results) end
  end}))
song_list.setOnItemClickListener(AdapterView.OnItemClickListener({onItemClick=function(p,v,pos,id)
    if currentList[pos+1] then playSong(pos+1,currentList) end
  end}))
tab_local.setOnClickListener(View.OnClickListener({onClick=function() showHomeList("local") end}))
tab_favorite.setOnClickListener(View.OnClickListener({onClick=function() showHomeList("favorite") end}))
tab_history.setOnClickListener(View.OnClickListener({onClick=function() showHomeList("history") end}))
btn_scan.setOnClickListener(View.OnClickListener({onClick=function() scanLocal() end}))
mini_player.setOnClickListener(View.OnClickListener({onClick=function()
    if currentSong then page="player"; home_page.setVisibility(View.GONE); search_page.setVisibility(View.GONE); player_page.setVisibility(View.VISIBLE) else toast("请先选择歌曲") end
  end}))
btn_mini_play.setOnClickListener(View.OnClickListener({onClick=function() togglePlay() end}))
btn_mini_next.setOnClickListener(View.OnClickListener({onClick=function() playSong(currentIndex+1,currentList) end}))
btn_player_back.setOnClickListener(View.OnClickListener({onClick=function() page="home"; player_page.setVisibility(View.GONE); home_page.setVisibility(View.VISIBLE) end}))
btn_player_play.setOnClickListener(View.OnClickListener({onClick=function() togglePlay() end}))
btn_player_prev.setOnClickListener(View.OnClickListener({onClick=function() playSong(currentIndex-1,currentList) end}))
btn_player_next.setOnClickListener(View.OnClickListener({onClick=function() playSong(currentIndex+1,currentList) end}))
btn_player_favorite.setOnClickListener(View.OnClickListener({onClick=function() toggleFavorite() end}))
btn_open_download.setOnClickListener(View.OnClickListener({onClick=function() openDownload() end}))
btn_download_back.setOnClickListener(View.OnClickListener({onClick=function() closeDownload() end}))
btn_player_download.setOnClickListener(View.OnClickListener({onClick=function() downloadCurrent() end}))
download_list.setOnItemClickListener(AdapterView.OnItemClickListener({onItemClick=function(p,v,pos,id)
    local t=downloadTasks[pos+1]
    if not t then return end
    if t.status=="失败" then
      retryDownload(t); startDownloadQueue(renderDownloadList); renderDownloadList(); toast("已重新加入下载")
    elseif t.status=="已完成" then
      toast("文件保存在："..tostring(t.path))
    elseif t.status=="等待中" then
      toast("等待下载")
    end
  end}))
player_seek.setOnSeekBarChangeListener(SeekBar.OnSeekBarChangeListener({
  onStartTrackingTouch=function() seeking=true end,
  onStopTrackingTouch=function(bar)
    seeking=false
    if mp and prepared then pcall(function() mp.seekTo(math.floor(mp.getDuration()*bar.getProgress()/100)) end) end
  end,
  onProgressChanged=function(bar,p,fromUser) end
}))

localSongs=loadSongs("local_songs")
favorites=loadSongs("favorites")
history=loadSongs("play_history")
searchHistory=loadStrings("search_history")
showHomeList("local"); refreshSearchHistory(); updateMini(); updateFav(); updatePlayMode()
if #localSongs==0 then toast("首次使用，请点击“扫描本地音乐”") end

-- 首次启动免责声明
local function showDisclaimer()
  pcall(function()
    if prefs.getBoolean("disclaimer_accepted", false) then return end
    local dlg=AlertDialog.Builder(activity)
    dlg.setTitle("免责声明")
    dlg.setMessage("本应用为个人学习交流作品，音乐与歌词均来自网络第三方接口，仅供个人学习使用，请勿用于商业用途。若喜欢请支持正版。\n\n继续使用即表示您已知悉并同意以上声明。")
    dlg.setPositiveButton("我知道了", DialogInterface.OnClickListener({onClick=function()
      prefs.edit().putBoolean("disclaimer_accepted", true).apply()
    end}))
    dlg.setCancelable(false)
    dlg.show()
  end)
end
showDisclaimer()

function onKeyDown(code,event)
  if code==KeyEvent.KEYCODE_BACK then
    if page=="search" then closeSearch(); return true
     elseif page=="download" then closeDownload(); return true
     elseif page=="player" then page="home"; player_page.setVisibility(View.GONE); home_page.setVisibility(View.VISIBLE); return true end
  end
  return false
end
function onDestroy()
  stopProgress()
  if mp then pcall(function() if mp.isPlaying() then mp.stop() end; mp.release() end); mp=nil end
end
