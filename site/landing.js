const $=q=>document.querySelector(q), all=q=>Array.from(document.querySelectorAll(q))
const reduced=matchMedia('(prefers-reduced-motion: reduce)')
const platform=$('#platform'), viewer=$('#viewer')
function selectOS(i){
 all('.platforms button').forEach((b,n)=>b.setAttribute('aria-pressed',n===i))
 $('#mac').inert=i!==0
 $('#windows').inert=i===0
}
all('.platforms button').forEach((b,i)=>b.onclick=()=>selectOS(i))
all('.get').forEach(b=>b.onclick=openDownload)
all('dialog').forEach(d=>{
 d.querySelector('.close').onclick=()=>d.close()
 d.onclick=e=>{const r=d.getBoundingClientRect();if(e.target===d && (e.clientX<r.left||e.clientX>r.right||e.clientY<r.top||e.clientY>r.bottom))d.close()}
})

const root = document.documentElement
function syncVisibility(){
  root.classList.toggle('paused',document.hidden)
}
document.addEventListener('visibilitychange',syncVisibility)
syncVisibility()
const theme = $('#theme')
function setTheme(dark) {
  root.classList.toggle('dark',dark)
  theme.setAttribute('aria-pressed',dark)
}
try { setTheme(sessionStorage.aerDark==='true') } catch {}
theme.onclick=()=>{
  setTheme(!root.classList.contains('dark'))
  try { sessionStorage.aerDark=root.classList.contains('dark') } catch {}
}

const ease='cubic-bezier(.2,.75,.19,1)'
const motion=()=>!document.hidden && !reduced.matches
if ($('#tour')) {
  // A drag can leave :focus-visible on a custom control in WebKit.
  document.addEventListener('pointerdown',()=>root.classList.add('using-pointer'),true)
  document.addEventListener('keydown',e=>{
    if(!e.metaKey&&!e.ctrlKey&&!e.altKey)root.classList.remove('using-pointer')
  },true)
  initTour()
  const islandObserver=new IntersectionObserver(([entry],observer)=>{
    if(!entry.isIntersecting)return
    observer.disconnect()
    initIsland()
  },{rootMargin:'120px'})
  islandObserver.observe($('.sample-window'))
}
initScroll()
entrances()

function initTour(){
  const slides=[
    ['mist','Vertical Tabs','A vertical sidebar on a misty forest desktop'],
    ['koi','New Tab','A koi pond behind the search field and top tabs'],
    ['peek','Link Peek','A Wikipedia preview over NASA’s Saturn page','saturnfocus'],
    ['split2','Split View','Two MacBook pages side by side'],
    ['10player','aer Island','Music controls at the top of a new tab','10compact'],
    ['summer','Custom Wallpapers','A summer landscape with the tab list on the left'],
    ['overview','Tab Overview','All six tabs in one overview'],
    ['29pocket','Pocket','A saved image, link and note above GitHub','29tray'],
    ['dive','Dark Mode','The Dive wallpaper in dark mode with tabs along the top'],
    ['forest','Sidebar Player','Music controls in the sidebar next to GitHub'],
    ['winter','Winter Lights','A string of lights over vertical tabs'],
    ['icons','Compact Tabs','A narrow strip of icons over the forest'],
    ['museum','Adaptive Glass','The toolbar picks up the colors of the Van Gogh Museum']
  ]
  const rail=$('.rail'),track=$('.track'),toggle=$('.play'),bar=$('.time i')
  const count=slides.length,wrap=n=>(n%count+count)%count,pad=n=>String(n).padStart(2,'0')
  const clamp=(value,min,max)=>Math.max(min,Math.min(max,value))
  const cards=new Map(),delay=5000
  let pos=0,goal=0,velocity=0,frame=0,drag=null,lastTime=0,shown=-1,stepWidth=0
  let paused=reduced.matches,inView=false,timer,progress
  const source=key=>'img/'+key+'.jpg?v=motion-1'
  $('.total').textContent=pad(count)
  function card(i){
    if(cards.has(i))return cards.get(i)
    const [key,,alt]=slides[i]
    const el=i===0?$('.slide'):document.createElement('div')
    el.className='slide'
    if(i!==0){
      const img=new Image()
      img.alt=alt
      img.decoding='async'
      img.fetchPriority='low'
      img.src=source('960/'+key)
      el.append(img)
      track.append(el)
    }
    const label=document.createElement('span')
    label.className='peek-label'
    label.textContent=slides[i][1]
    label.setAttribute('aria-hidden','true')
    el.append(label)
    cards.set(i,el)
    return el
  }
  // Fan out behind the front window, clearing its edge before changing order.
  function render(){
    const nearest=Math.round(pos)
    for(let n=nearest-3;n<=nearest+3;n++){
      const offset=n-pos,el=card(wrap(n))
      const depth=Math.abs(offset)
      const side=Math.sign(offset)
      const t=Math.min(1,depth)
      const phase=t*t*(3-2*t)
      const exit=clamp(depth-1,0,1)
      const x=depth<.5 ? depth : .5+.25*(1-Math.exp(-2.45*(depth-.5)))+.14*exit+.58*Math.max(0,depth-2)
      const scale=1-.16*phase-.18*exit
      const tilt=(phase*5.8+exit*5.2)*side
      const y=(phase*4-exit*9)
      el.style.zIndex=String(100-Math.round(depth*20))
      el.style.transform='translate3d('+side*x*stepWidth+'px,'+(y-50)+'%,0) rotate('+tilt+'deg) scale('+scale+')'
      el.style.setProperty('--shade',String(.075*phase+.16*exit))
      el.dataset.side=String(n-nearest)
      el.style.visibility='visible'
      el.setAttribute('aria-hidden',n!==nearest)
    }
    for(const [i,el] of cards){
      if(Math.min(wrap(i-nearest),wrap(nearest-i))>3)el.style.visibility='hidden'
    }
    const i=wrap(nearest)
    if(i!==shown){
      shown=i
      // Keep the original resolution for the active desktop slide and the viewer.
      if(track.clientWidth*devicePixelRatio>960 && i!==0){
        card(i).querySelector('img').src=source(slides[i][0])
      }
      const label=$('.label strong')
      label.textContent=slides[i][1]
      $('.number').textContent=pad(i+1)
      rail.setAttribute('aria-label',slides[i][1]+', '+(i+1)+' of '+count+'. Use arrow keys to browse, Enter to enlarge.')
      if(motion()&&!viewer.open){
        label.getAnimations().forEach(a=>a.cancel())
        label.animate([{opacity:0,transform:'translateY(6px)'},{opacity:1,transform:'none'}],{duration:360,easing:ease})
      }
      if(viewer.open)showBig()
    }
  }
  function size(){
    stepWidth=track.clientWidth
    render()
  }
  function showBig(){
    const [key,name,alt,compact]=slides[shown]
    $('#viewer img').src=source(key)
    $('#viewer img').alt=alt
    $('.viewerBar p').textContent=name
    $('#viewer img').style.cursor=compact?'pointer':'default'
    $('#viewer img').title=compact?'Click to compare':''
  }
  function stop(){
    clearTimeout(timer)
    if(progress)progress.cancel()
  }
  function schedule(){
    stop()
    if(paused||!inView||document.hidden||viewer.open||platform.open||drag||frame)return
    if(!reduced.matches)progress=bar.animate([{transform:'scaleX(0)'},{transform:'scaleX(1)'}],{duration:delay,fill:'forwards'})
    timer=setTimeout(()=>go(goal+1),delay)
  }
  function setPlay(){
    const name=paused?'Play slideshow':'Pause slideshow'
    toggle.setAttribute('aria-label',name)
    toggle.title=name
    toggle.querySelector('path').setAttribute('d',paused?'M6 4l9 6-9 6Z':'M7 5v10m6-10v10')
    schedule()
  }
  toggle.onclick=()=>{paused=!paused;setPlay()}
  function settle(){
    cancelAnimationFrame(frame)
    frame=0;pos=goal;velocity=0
    render();schedule()
  }
  function tick(now){
    const dt=clamp((now-lastTime)/1000,.001,.04)
    lastTime=now
    const k=11.5,d=pos-goal,f=velocity+k*d,decay=Math.exp(-k*dt)
    pos=goal+(d+f*dt)*decay
    velocity=(velocity-f*k*dt)*decay
    if(Math.abs(pos-goal)<.001 && Math.abs(velocity)<.025){settle();return}
    render();frame=requestAnimationFrame(tick)
  }
  function go(n){
    dismissHint()
    stop()
    goal=n
    if(!motion()||viewer.open){settle();return}
    if(!frame){
      lastTime=performance.now()
      frame=requestAnimationFrame(tick)
    }
  }
  function zoom(){
    goal=Math.round(pos)
    viewer.showModal()
    settle();showBig()
  }
  for(const dir of [-1,1]){
    all(dir===1?'.next':'.prev').forEach(b=>{
      b.innerHTML='<svg viewBox="0 0 24 24" aria-hidden="true"><path d="'+(dir<0?'M15 5l-7 7 7 7':'M9 5l7 7-7 7')+'"/></svg>'
      b.onclick=()=>go(goal+dir)
    })
  }
  for(const host of [$('#tour'),viewer]){
    host.onkeydown=e=>{
      if(e.key==='ArrowLeft'||e.key==='ArrowRight'){
        e.preventDefault();go(goal+(e.key==='ArrowRight'?1:-1))
      }
      if(e.key==='Enter'&&e.target===rail){e.preventDefault();zoom()}
      if(e.code==='Space' && e.target===rail){e.preventDefault();toggle.click()}
    }
  }
  for(const el of [rail,$('#viewer img')]){
    el.onpointerdown=e=>{
      if(!e.isPrimary||e.button!==0)return
      if(e.isTrusted)el.setPointerCapture(e.pointerId)
      stop();cancelAnimationFrame(frame);frame=0;velocity=0
      drag={id:e.pointerId,x:e.clientX,y:e.clientY,at:pos,last:e.clientX,time:performance.now()}
    }
    el.onpointermove=e=>{
      if(!drag||drag.id!==e.pointerId||viewer.open)return
      const dx=drag.x-e.clientX,dy=drag.y-e.clientY
      if(!drag.moved && Math.abs(dx)<Math.max(4,Math.abs(dy)))return
      const now=performance.now()
      velocity=clamp((drag.last-e.clientX)*1000/stepWidth/Math.max(12,now-drag.time),-4,4)
      drag.last=e.clientX;drag.time=now;drag.moved=true
      pos=drag.at+dx/stepWidth;render()
    }
    el.onpointerup=e=>{
      if(!drag||drag.id!==e.pointerId)return
      const dx=drag.x-e.clientX,dy=drag.y-e.clientY,from=Math.round(drag.at)
      drag=null
      if(Math.abs(dx)>Math.max(25,Math.abs(dy))){
        const target=Math.round(pos+velocity*.075)
        go(target===from||viewer.open?from+Math.sign(dx):target)
      }else if(Math.hypot(dx,dy)<7 && viewer.open){
        const [key,,,compact]=slides[shown]
        if(compact){
          const img=$('#viewer img')
          img.src=source(img.getAttribute('src')===source(key)?compact:key)
        }
      }else if(Math.hypot(dx,dy)<7&&!viewer.open){
        const r=track.getBoundingClientRect()
        if(e.clientX<r.left||e.clientX>r.right)go(from+(e.clientX<r.left?-1:1))
        else zoom()
      }else go(from)
    }
    el.onpointercancel=()=>{drag=null;go(goal)}
  }
  function dismissHint(){
    const el=track.querySelector('[data-hover]')
    if(el)el.removeAttribute('data-hover')
  }
  rail.addEventListener('pointermove',e=>{
    if(e.pointerType!=='mouse'||frame||drag||innerWidth<960)return
    const r=track.getBoundingClientRect()
    const n=e.clientX<r.left?-1:e.clientX>r.right?1:0
    const el=card(wrap(goal+n))
    if(!el.hasAttribute('data-hover'))dismissHint()
    if(n)el.setAttribute('data-hover','')
  })
  rail.addEventListener('pointerleave',dismissHint)
  rail.addEventListener('pointerdown',dismissHint)
  // Ignore sideways drift during vertical scrolling and advance once per swipe.
  let lastWheel=-Infinity,travel=0,locked=false
  rail.addEventListener('wheel',e=>{
    if(e.ctrlKey||e.metaKey)return
    const now=performance.now()
    if(now-lastWheel>195){travel=0;locked=false}
    lastWheel=now
    const dx=e.shiftKey&&!e.deltaX?e.deltaY:e.deltaX
    if(!e.shiftKey&&Math.abs(e.deltaY)>Math.abs(dx)){
      if(Math.abs(e.deltaY)>2)locked=true
      return
    }
    if(!dx)return
    if(e.cancelable)e.preventDefault()
    if(locked)return
    travel+=dx*(e.deltaMode===1?18:e.deltaMode===2?stepWidth:1)
    if(Math.abs(travel)>=28){locked=true;go(goal+Math.sign(travel))}
  },{passive:false})
  new IntersectionObserver(([entry])=>{
    inView=entry.intersectionRatio>=.32
    schedule()
  },{threshold:[0,.32]}).observe(rail)
  new ResizeObserver(size).observe(track)
  document.addEventListener('visibilitychange',()=>{drag=null;settle()})
  reduced.addEventListener?.('change',()=>{paused=reduced.matches;setPlay();settle()})
  for(const d of [viewer,platform])new MutationObserver(schedule).observe(d,{attributes:true,attributeFilter:['open']})
  size();setPlay()
}

function entrances(){
  if(!('IntersectionObserver' in window))return
  const targets=[
   'header .brand, header nav, header .tools','.hero h1,.hero p,.hero button',
   '.rail,.transport','#compare-title,.workbench',
   '.install > *','#faq h2,#faq details','.columns nav','.credit,.word-mask',
   '.journal h1,.journal>p,.journal details'
  ]
  const curve='cubic-bezier(.2,.7,.25,1)'
  const running=new Set()
  function rise(el,from,duration,delay){
    const animation=el.animate([from,{opacity:1,transform:'none'}],{
      duration,delay,fill:'backwards',easing:curve
    })
    running.add(animation)
    animation.onfinish=animation.oncancel=()=>running.delete(animation)
  }
  function reveal(el){
    appear.unobserve(el)
    el.style.removeProperty('opacity')
    if(!motion()||el.matches(':focus-within'))return
    const delay=Number(el.dataset.delay)
    if(el.matches('.word-mask')){
      rise(el.firstElementChild,{transform:'translateY(60%)',opacity:.3},1450,0)
    }else if(el.matches('.hero h1')){
      el.querySelectorAll('.line span').forEach((line,i)=>{
        rise(line,{transform:'translateY(105%)',opacity:0},950,delay+i*95)
      })
    }else{
      const wide=el.matches('.rail,.workbench')
      const offset=el.closest('header')?12:24
      rise(el,{opacity:0,transform:'translateY('+offset+'px)'+(wide?' scale(.98)':'')},wide?1100:950,delay)
    }
  }
  const appear=new IntersectionObserver(entries=>{
    for(const entry of entries)if(entry.intersectionRatio>=.12)reveal(entry.target)
  },{threshold:.12,rootMargin:'0px 0px -4% 0px'})
  targets.forEach((selector,group)=>{
    all(selector).forEach((el,i)=>{
      el.dataset.delay=group===1?90+i*135:group===2?125+i*80:Math.min(i,3)*65
      if(motion())el.style.opacity='0'
      appear.observe(el)
    })
  })
  function revealPending(){
    for(const el of all('[data-delay]')) {
      el.style.removeProperty('opacity')
      appear.unobserve(el)
    }
    for(const animation of running)animation.cancel()
  }
  document.addEventListener('focusin',e=>{
    const el=e.target.closest('[data-delay]')
    if(!el)return
    appear.unobserve(el)
    el.style.removeProperty('opacity')
    for(const animation of running)if(el.contains(animation.effect.target))animation.cancel()
  })
  reduced.addEventListener?.('change',revealPending,{once:true})
  all('details').forEach(el=>el.addEventListener('toggle',()=>{
    if(el.open && motion())el.animate([{opacity:.6},{opacity:1}],{duration:310,easing:ease})
  }))
  all('#viewer').forEach(el=>new MutationObserver(()=>{
    if(el.open && motion())el.animate([{opacity:0,transform:'translateY(12px) scale(.975)'},{opacity:1,transform:'none'}],{duration:360,easing:ease})
  }).observe(el,{attributes:true,attributeFilter:['open']}))
}

// Keep the real scroll position, including the scrollbar, anchors and keyboard navigation.
function initScroll(){
  let frame=0,position=0,goal=0,last=0,written=0,lastWheel=-Infinity,smoothing=100
  const limit=()=>Math.max(0,root.scrollHeight-root.clientHeight)
  function cancel(){
    cancelAnimationFrame(frame)
    frame=0
  }
  function advance(now){
    frame=0
    if(!motion()||document.querySelector('dialog[open]')||Math.abs(scrollY-written)>2)return
    const dt=Math.min(65,Math.max(1,now-last))
    last=now
    goal=Math.min(goal,limit())
    position+=(goal-position)*(1-Math.exp(-dt/smoothing))
    if(Math.abs(goal-position)<.55)position=goal
    window.scrollTo({top:position,behavior:'instant'})
    written=window.scrollY
    if(position!==goal)frame=requestAnimationFrame(advance)
  }
  window.addEventListener('wheel',e=>{
    if(!motion()||e.defaultPrevented||e.ctrlKey||e.metaKey||e.shiftKey||
       !e.cancelable||!e.deltaY||Math.abs(e.deltaX)>Math.abs(e.deltaY)||
       document.querySelector('dialog[open]'))return
    const now=performance.now()
    const dy=e.deltaY*(e.deltaMode===1?18:e.deltaMode===2?innerHeight:1)
    const max=limit()
    if(!frame||Math.abs(scrollY-written)>2||dy*(goal-position)<0){
      cancel()
      last=now-8
      position=written=goal=scrollY
    }
    if(!frame && ((dy<0&&scrollY<=0)||(dy>0&&scrollY>=max)))return
    e.preventDefault()
    // Frequent pixel deltas already carry trackpad inertia.
    smoothing=now-lastWheel<38 && !e.deltaMode?62:118
    lastWheel=now
    goal=Math.min(max,Math.max(0,goal+dy))
    if(!frame)frame=requestAnimationFrame(advance)
  },{passive:false})
  for(const type of ['pointerdown','keydown','touchstart','hashchange','resize','pagehide'])
    window.addEventListener(type,cancel,{passive:true,capture:true})
}

function openDownload(){
  selectOS(0)
  $('.checksum').open=false
  platform.showModal()
  platform.scrollTop=0
  $('#choose').focus({preventScroll:true})
}

const eye=$('.eyelid')
if(eye){
  $('.appmark').addEventListener('pointerenter',()=>{
    if(!motion()||eye.getAnimations().length)return
    const glance=(offset,x=0,y=0,h=1)=>({
      offset, transform:'translate('+x+'px,'+y+'px) scaleY('+h+')',easing:'ease-in-out'
    })
    eye.animate([
      glance(0),glance(.09,-8,-3),glance(.23,-8,-3),
      glance(.30,-8,-3,.09),glance(.37,-8,-3),
      glance(.51,8,1),glance(.68,8,1),glance(.75,8,1,.09),
      glance(.82,8,1),glance(1)
    ],{duration:2270})
  })
}

function initIsland(){
  const win=$('.sample-window'), hit=win.querySelector('.hit-area')
  const cursor=win.querySelector('.demo-cursor'), caption=$('.narration span')
  const titles={apple:'MacBook Air on Apple’s website',second:'X post draft',new:'New Tab'}
  const tracks=[
    ['Lucid Dreams','Juice WRLD','3:59','url(img/lucid.jpg?v=motion-1)'],
    ['One Dance','Drake','2:53','url(img/views.jpg?v=motion-1)'],
    ['Breathe','Yeat','2:50','url(img/2093.jpg?v=motion-1)']
  ]
  // Keep the glass and its contents mounted so a reversal starts at the current size.
  const island=document.createElement('div')
  island.className='live-island'
  island.innerHTML=`
    <div class="island-head"><i class="art"></i><i class="stash"></i><b></b>
      <span class="meter"><i></i><i></i><i></i><i></i><i></i></span></div>
    <div class="music-row"><i class="art"></i><div class="song"><strong></strong><span></span></div>
      <div class="music-buttons"></div><div class="progress">0:42<i></i><span></span></div></div>
    <div class="link-row"><span>MacBook Air.jpg</span><i>×</i></div>
    <div class="pocket-detail"><strong>‹　 MacBook Air.jpg</strong>
      <div class="mac-photo"></div><span>Drag to upload or insert</span></div>
    <svg class="pin-icon" viewBox="0 0 24 24" aria-hidden="true"><path d="M6 3h12l-2 3v5l4 4H4l4-4V6Z M12 15v6"/></svg><div class="lens"></div>`
  win.insertBefore(island,hit)
  const part=q=>island.querySelector(q)
  function morph(kind){
    const search=panel==='search', full=['player','pocket','detail'].includes(panel)
    const stash=(saved||panel==='target')&&site!=='new'&&panel!=='player'
    const [title,artist,time,art]=tracks[track]
    const before=island.dataset.panel
    island.classList.toggle('still',!motion()||before===undefined||kind==='instant')
    island.classList.toggle('flight',search||before==='search')
    island.classList.toggle('saved',stash)
    island.classList.toggle('paused',paused)
    island.dataset.panel=panel
    island.classList.toggle('pinned',pinned)
    island.style.setProperty('--played',track===0?'18%':'24%')
    island.style.width=x(search?560:full?326:stash?298:230)
    island.style.height=y(search?64:panel==='player'?148:panel==='detail'?255:panel==='pocket'?76:36)
    island.style.top=y(search?150:10)
    island.style.setProperty('--art',art)
    part('b').textContent=site==='new'?title:site==='apple'?'www.apple.com':'x.com'
    part('strong').textContent=title
    part('.song span').textContent=artist
    part('.progress span').textContent=time
    island.setAttribute('aria-label',title+' — '+artist)
    if(motion()&&kind==='track'){
      for(const el of island.querySelectorAll('.art,.song')){
        el.animate([{opacity:0,transform:'translateY(0.6cqw) scale(.94)'},{opacity:1,transform:'none'}],{duration:300,easing:ease})
      }
    }
  }
  let site='apple', panel='', track=0, paused=false, attached=false, pinned=false, saved=false, query=''
  let auto=false, ready=true, visible=false, raf, drag, tag, revision=0
  let frame=document.createElement('div')
  frame.className='frame'
  win.insertBefore(frame,hit)
  frame.append($('#live-page'))

  // Every position comes from the same 1080 × 680 point aer window.
  const x=n=>n/1080*100+'%', y=n=>n/680*100+'%'
  function box(el,left,top,width,height){
    Object.assign(el.style,{left:x(left),top:y(top),width:x(width),height:y(height)})
  }
  const src=name=>'scenes/'+name+'.jpg?v=motion-1'
  function photo(name,clip,offset=0){
    const img=new Image()
    img.alt='';img.draggable=false;img.src=src(name)
    if(clip)img.style.clipPath=clip
    if(offset)img.style.transform='translateX('+x(offset)+')'
    return img
  }
  function say(text){
    if(caption.textContent===text)return
    caption.textContent=text
    if(motion())caption.animate([{opacity:0,transform:'translateY(4px)'},{opacity:1,transform:'none'}],{duration:300,easing:ease})
  }
  function message(){
    if(panel==='player')return 'Change tracks without leaving the page.'
    if(panel==='search')return 'Find an open tab from the address bar.'
    if(panel==='detail')return 'Drag the photo into your draft.'
    if(panel==='pocket')return 'Click the photo to preview it.'
    if(panel==='target')return 'Drop the photo into Pocket.'
    if(panel==='menu')return 'Open the aer menu.'
    if(panel==='downloads')return 'Check your downloads.'
    if(site==='new')return 'Open a fresh tab.'
    if(attached&&site==='second')return 'Pick it up here. Drop it anywhere.'
    if(saved)return site==='apple'?'Saved to Pocket.':'Open Pocket to get your photo.'
    if(site==='second')return 'Switch back to Apple from the tab bar.'
    return auto&&win.hasAttribute('data-demo')?'Drag the MacBook photo into Pocket.':'Change tracks without leaving the page.'
  }
  const xMatch=()=>site==='apple' && query && 'x.com'.startsWith(query)
  function scene(){
    if(panel==='search' && xMatch())return 'q4'
    if(panel && !['player','pocket','detail','target'].includes(panel))return site==='apple'?panel:site+'-'+panel
    return site
  }
  function compose(name){
    const layer=document.createElement('div')
    layer.className='frame'
    const img=photo(name==='q4'?'search':name)
    img.alt=titles[site]+(panel?', '+panel:'')+' in aer'
    layer.append(img)
    if(panel==='search'){
      layer.append(photo(name==='q4'?'search':name,'inset(24.7% 70.3% 71.2% 29.25%)',-6))
      if(name==='q4')layer.append(photo('q4','inset(31.8% 0 0 0)'))
    }else{
      // Stretch an empty slice of this site's toolbar over the baked-in pill.
      const strip=document.createElement('div')
      strip.className='clean-strip'
      strip.style.backgroundImage='url('+src(name)+')'
      layer.append(strip)
    }
    if(name==='second'){
      const page=document.createElement('div')
      page.className='x-page'
      page.innerHTML=`
        <div class="x-nav"><strong>𝕏</strong><b>Home</b>Explore<br>Notifications<br>Messages<br>Bookmarks<br>Profile<br>More<div>Post</div></div>
        <div class="x-feed"><div class="x-tabs"><b>For you</b>Following</div>
          <div class="x-draft"><i></i>What’s happening?
            <div class="mac-photo" role="img" aria-label="MacBook Air attachment"></div>
            <div class="x-reply">◎　Everyone can reply</div>
            <div class="x-actions">
              <svg viewBox="0 0 148 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round">
                <rect x="2" y="2" width="16" height="16" rx="3"/><circle cx="7" cy="7" r="1.5"/><path d="m3 16 4-4 2 2 5-6 4 5"/>
                <rect x="34" y="2" width="19" height="16" rx="3"/><text x="36" y="13" fill="currentColor" stroke="none" font-size="8" font-weight="700">GIF</text>
                <path d="M67 4h3m3 0h6M67 10h3m3 0h11M67 16h3m3 0h8"/>
                <circle cx="107" cy="10" r="8"/><path d="M103 12q4 5 8 0m-7-4h1m4 0h1M139 18q-12-11 0-16 12 5 0 16Z"/><circle cx="139" cy="8" r="2"/>
              </svg><b>Post</b>
            </div>
          </div>
          <div class="x-post"><i></i><b>aer.</b>　@aer　·　2h<div></div></div>
        </div>
        <div class="x-side"><div>⌕　Search</div><section><b>What’s happening</b>Trending in Technology<strong>MacBook Air</strong>Technology · Trending<strong>Design</strong>Trending<strong>Photography</strong></section></div>`
      layer.append(page)
    }
    return layer
  }
  function transition(layer,old,kind){
    if(!motion()||kind==='instant'){old.remove();return}
    const opening=kind==='search', closing=old.dataset.name?.includes('search')||old.dataset.name==='q4'
    const out=closing||kind==='close'
    if(out)old.style.zIndex=1
    const anim=(out?old:layer).animate(out?[{opacity:1},{opacity:0}]:[{opacity:0},{opacity:1}],{
      duration:opening?155:closing?120:kind==='switch'?340:180,
      delay:opening?195:0,fill:'both',easing:ease
    })
    anim.onfinish=()=>old.remove()
  }
  function draw(kind='fade'){
    const id=++revision, name=scene()
    say(message())
    win.classList.toggle('attached',attached)
    morph(kind)
    win.dataset.frame=name
    if(frame.dataset.name===name)return
    const layer=compose(name)
    layer.dataset.name=name
    const paint=()=>{
      if(id!==revision)return
      for(const el of win.querySelectorAll('.frame'))if(el!==frame)el.remove()
      frame.style.zIndex=''
      win.insertBefore(layer,hit)
      transition(layer,frame,kind)
      frame=layer
    }
    const photos=[...layer.querySelectorAll('img')]
    if(photos.every(img=>img.complete && img.naturalWidth))paint()
    else Promise.all(photos.map(img=>img.decode())).then(paint,()=>{
      if(id===revision)say('This preview could not load. Try another tab.')
    })
  }
  function show(next='',kind='fade'){
    const input=hit.querySelector('input')
    if(input?.value && motion()){
      const text=input.cloneNode()
      text.value=input.value
      text.inert=true
      frame.append(text)
    }
    panel=next;query=''
    draw(kind);controls()
  }
  function visit(page){
    if(site!=='new')lastSite=site
    site=page;show('','switch')
  }
  function change(delta){
    track=(track+delta+tracks.length)%tracks.length;paused=false
    draw('track')
  }
  function button(key,label,left,top,width,height,fn){
    const el=document.createElement('button')
    el.type='button';el.dataset.action=key;el.setAttribute('aria-label',label)
    box(el,left,top,width,height)
    el.onclick=e=>{
      stop();fn()
      if(!e.detail && !el.isConnected && !hit.contains(document.activeElement))
        (hit.querySelector('[data-action="'+key+'"]')||hit.querySelector('button'))?.focus({preventScroll:true})
    }
    hit.append(el)
    return el
  }
  const dismiss=()=>show('','close')
  function search(){
    show('search','search')
    if(!auto)hit.querySelector('input').focus({preventScroll:true})
  }
  function searchControls(){
    const input=document.createElement('input')
    input.type='text';input.autocomplete='off';input.spellcheck=false;input.maxLength=45
    input.setAttribute('aria-label','Find Apple or X in open tabs')
    box(input,312,153,442,57);hit.append(input)
    if(motion())input.animate([{opacity:0},{opacity:1}],{duration:140,delay:210,fill:'backwards'})
    const matches=()=>['apple','second'].filter(p=>(p==='apple'?'apple.com macbook air':'x.com').includes(query))
    const submit=()=>{const p=matches()[0];if(p)visit(p)}
    input.onkeydown=e=>{if(e.key==='Enter')submit()}
    input.oninput=()=>{
      query=input.value.trim().toLowerCase()
      if(scene()!==win.dataset.frame)draw('instant')
      if(!query||matches().length)say(message())
      if(query&&!matches().length)say('This preview includes Apple and X.')
      results()
    }
    button('submit','Go to the matching tab',760,152,56,60,submit)
    button('copy','Copy link',726,109,94,29,async()=>{
      const url=site==='apple'?'https://www.apple.com/macbook-air/':'https://x.com/'
      try{await navigator.clipboard.writeText(url);say('Link copied.')}catch{say(url)}
    })
    function results(){
      hit.querySelectorAll('[data-result]').forEach(b=>b.remove())
      const filtered=xMatch()
      const rows=filtered?[[296,'second'],[385,'second']]:[[296,'apple'],[353,'second'],[443,'second'],[493,'apple']]
      for(const [top,p] of rows){
        const el=button('result-'+p,'Open '+(p==='second'?'X':'Apple'),270,top-24,497,48,()=>visit(p))
        el.dataset.result=''
      }
    }
    results()
  }
  function togglePin(){
    pinned=!pinned
    draw()
    controls()
    if(motion())part('.pin-icon').animate([{scale:1},{scale:1.35},{scale:1}],{duration:340,easing:ease})
  }
  function controls(){
    hit.replaceChildren()
    if(panel==='search'){searchControls();return}
    button('downloads','Downloads',950,6,35,44,()=>panel==='downloads'?dismiss():show('downloads'))
    button('new','New tab',985,6,34,44,()=>visit('new'))
    button('menu','aer menu',1019,6,41,44,()=>panel==='menu'?dismiss():show('menu'))
    if(panel==='downloads'){button('close','Close downloads',675,258,35,34,dismiss);return}
    if(panel==='menu'){button('menu-downloads','Show downloads',779,98,284,36,()=>show('downloads'));return}
    if(panel==='player'){
      button('previous','Previous track',591,65,34,42,()=>change(-1))
      button('play',paused?'Play':'Pause',625,65,34,42,()=>{paused=!paused;draw();controls()})
      button('next','Next track',659,65,34,42,()=>change(1))
      button('cover','Collapse player',377,8,54,42,dismiss)
    }else if(panel==='pocket'||panel==='detail'){
      button('pocket','Collapse Pocket',416,8,40,38,dismiss)
      button('pin',pinned?'Unpin photo':'Pin photo',633,47,30,32,togglePin)
      if(panel==='detail'){
        button('back','Back to Pocket',384,47,45,33,()=>show('pocket'))
        if(site==='second')button('attach','Attach photo to draft',389,81,302,180,()=>drop(true)).onpointerdown=beginDrag
      }else{
        const photoButton=button('preview','Preview photo',389,47,243,33,()=>show('detail'))
        if(site==='second')photoButton.onpointerdown=beginDrag
        button('remove','Remove photo',663,47,35,35,()=>{saved=pinned=false;dismiss()})
      }
    }else{
      const width=site==='new'?350:520
      button('apple','Switch to Apple',18,55,width,34,()=>visit('apple'))
      button('second','Switch to X',site==='new'?368:542,55,width,34,()=>visit('second'))
      if(site==='new'){
        button('close','Close new tab',1020,54,43,36,()=>visit(lastSite))
        return
      }
      const player=()=>show('player','player')
      button('cover','Expand player',saved?390:424,7,38,42,player)
      button('wave','Expand player',saved?649:617,7,39,42,player)
      if(saved)button('pocket','Open Pocket',428,7,41,42,()=>show('pocket','player'))
      if(site==='second'&&attached)button('detach','Remove attachment',746,214,38,38,()=>{attached=false;show()})
      if(site==='apple'&&!saved){
        const mac=button('mac','Drag MacBook photo to Pocket',50,247,980,420,()=>{saved=true;show('pocket','player')})
        mac.onpointerdown=beginDrag
      }
    }
    if(site!=='new')button('address','Search open tabs',470,7,145,42,search)
  }
  let lastSite='apple'
  function carry(xPos,yPos){
    if(!tag){
      tag=document.createElement('span');tag.className='drag-photo mac-photo'
      win.append(tag)
      if(site==='second'){panel='';draw();say('Drop the photo into the post.')}
    }
    tag.style.left=x(xPos);tag.style.top=y(yPos)
    if(site==='second'){
      const rect=win.querySelector('.x-draft')?.getBoundingClientRect(), bounds=win.getBoundingClientRect()
      const px=bounds.left+xPos*bounds.width/1080,py=bounds.top+yPos*bounds.height/680
      win.classList.toggle('over-draft',!!rect&&px>=rect.left&&px<=rect.right&&py>=rect.top&&py<=rect.bottom)
    }else{
      const target=xPos>=390&&xPos<=690&&yPos>=0&&yPos<=54
      if(target!==(panel==='target')){panel=target?'target':'';draw()}
    }
  }
  function drop(ok){
    tag?.remove();tag=null;drag=null
    win.classList.remove('over-draft')
    if(site==='second'){
      if(ok)attached=true
      show(ok?'':'pocket')
    }else{
      saved=ok;show()
    }
  }
  function beginDrag(e){
    if(e.button!==0||drag!=null)return
    const source=e.currentTarget
    source.setPointerCapture(e.pointerId)
    drag=e.pointerId
    source.onpointermove=event=>{
      if(event.pointerId!==drag)return
      if(!tag&&Math.hypot(event.clientX-e.clientX,event.clientY-e.clientY)<4)return
      const r=win.getBoundingClientRect()
      carry((event.clientX-r.left)/r.width*1080,(event.clientY-r.top)/r.height*680)
    }
    source.onlostpointercapture=source.onpointercancel=()=>{if(drag!=null)drop(false)}
    source.onpointerup=event=>{
      if(event.pointerId!==drag)return
      if(tag)drop(site==='second'?win.classList.contains('over-draft'):panel==='target')
      else drag=null
    }
  }
  function stop(){
    ready=false
    if(!auto)return
    auto=false
    cancelAnimationFrame(raf)
    delete win.dataset.demo
    if(tag)drop(false)
  }
  win.addEventListener('pointerdown',stop,true)
  win.addEventListener('focusin',stop)
  win.addEventListener('click',e=>{
    if(e.target===win&&panel&&!drag){stop();dismiss()}
  })
  document.addEventListener('keydown',e=>{
    if(e.key==='Escape'&&visible&&panel&&!viewer.open&&!platform.open){stop();dismiss()}
  })
  function tour(){
    auto=true;track=0;saved=attached=pinned=paused=false;site='apple';show('','instant')
    let t=0,previous=0,step=0,flight,px=308,py=326
    function fly(tx,ty,duration,bend=0){
      flight={tx,ty,duration,bend,fromX:px,fromY:py,start:t}
    }
    function press(){
      cursor.animate([{scale:1},{scale:.74},{scale:1}],{duration:225})
    }
    const actions=[
      [550,()=>{win.dataset.demo='';fly(443,28,900,-48)}],
      [1580,()=>{press();show('player','player')}],
      [2030,()=>fly(673,85,700,20)],
      [2860,()=>{press();change(1)}],
      [3800,()=>{press();change(1)}],
      [4480,()=>{press();change(1)}],
      [4640,()=>fly(396,28,550,-10)],
      [5280,()=>{press();dismiss()}],
      [5540,()=>fly(361,375,730,-60)],
      [6430,()=>{press();carry(px,py)}],
      [6660,()=>fly(448,29,1100,20)],
      [7900,()=>{press();drop(true)}],
      [8620,()=>fly(544,28,490,10)],
      [9290,()=>{press();search();fly(575,182,520,32)}],
      ...Array.from('x.com',(_,i)=>[10060+i*146,()=>{
        const input=hit.querySelector('input')
        input.value='x.com'.slice(0,i+1);input.oninput()
      }]),
      [11020,()=>fly(477,294,540,-22)],
      [11750,()=>{press();visit('second')}],
      [12700,()=>fly(446,27,780,-50)],
      [13600,()=>{press();show('pocket','player')}],
      [14150,()=>fly(512,65,510,20)],
      [14800,()=>{press();show('detail')}],
      [15450,()=>fly(531,151,520,-10)],
      [16150,()=>{press();carry(px,py)}],
      [16350,()=>fly(460,283,1150,40)],
      [17700,()=>{press();drop(true)}],
      [18350,()=>fly(823,468,870,24)],
      [19800,stop]
    ]
    function tick(now){
      if(previous)t+=Math.min(90,now-previous)
      previous=now
      while(step<actions.length&&t>=actions[step][0])actions[step++][1]()
      if(!auto)return
      if(flight){
        const {tx,ty,start,duration,fromX,fromY,bend}=flight
        const v=Math.min(1,(t-start)/duration),p=v*v*(3-2*v)
        px=fromX+(tx-fromX)*p;py=fromY+(ty-fromY)*p+Math.sin(Math.PI*p)*bend
        if(tag)carry(px,py)
        if(v>=1)flight=null
      }
      cursor.style.left=x(px);cursor.style.top=y(py)
      raf=requestAnimationFrame(tick)
    }
    raf=requestAnimationFrame(tick)
  }
  function sync(){
    if(visible&&motion()&&!platform.open&&!viewer.open){
      if(ready&&!win.contains(document.activeElement)){ready=false;tour()}
    }else if(auto){stop();show('','instant')}
  }
  draw('instant');controls()
  new IntersectionObserver(([entry])=>{
    visible=entry.intersectionRatio>=.45
    sync()
    if(!entry.isIntersecting){
      ready=true
      if(win.contains(document.activeElement))document.activeElement.blur()
    }
  },{threshold:[0,.45]}).observe(win)
  document.addEventListener('visibilitychange',sync)
  for(const d of [viewer,platform])new MutationObserver(sync).observe(d,{attributes:true,attributeFilter:['open']})
  reduced.addEventListener?.('change',sync)
}
