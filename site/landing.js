'use strict';

window.__landingReady = true;

const $ = selector => document.querySelector(selector);
const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');

function revealOnView() {
  const hero = $('.hero');
  const threshold = 0.15;

  function reveal(element) {
    for (const word of element.querySelectorAll('.reveal-word:not(.is-done)')) {
      const text = word.firstElementChild;
      const fallback = setTimeout(finish, 1150);
      function finish() {
        clearTimeout(fallback);
        text.removeEventListener('transitionend', onTransitionEnd);
        word.classList.add('is-done');
      }
      function onTransitionEnd(event) {
        if (event.propertyName === 'transform') finish();
      }
      text.addEventListener('transitionend', onTransitionEnd);
    }
    element.classList.add('is-in');
  }

  function finishMasksForReducedMotion() {
    if (reducedMotion.matches) {
      document.querySelectorAll('.reveal-word').forEach(word => word.classList.add('is-done'));
    }
  }

  try {
    finishMasksForReducedMotion();
    reducedMotion.addEventListener('change', finishMasksForReducedMotion);
    const observer = new IntersectionObserver(entries => {
      for (const entry of entries) {
        if (entry.intersectionRatio < threshold) continue;
        if (entry.target === hero) {
          hero.querySelectorAll('[data-reveal]').forEach(reveal);
        } else {
          reveal(entry.target);
        }
        observer.unobserve(entry.target);
      }
    }, {threshold, rootMargin: '0px 0px -8% 0px'});
    // Reveal the hero as a group so its bottom arrow follows the same sequence.
    observer.observe(hero);
    document.querySelectorAll('[data-reveal]').forEach(element => {
      if (!hero.contains(element)) observer.observe(element);
    });
  } catch {
    document.documentElement.classList.remove('js');
  }
}
revealOnView();

function playDemoClips() {
  const video = $('#demo-clip');
  const controls = $('.demo-clips');
  const buttons = [...controls.querySelectorAll('button')];
  const mediaVersion = '?v=2';
  let current = 0;
  let inView = false;
  let failed = false;

  function showPoster() {
    if (!video.hasAttribute('src')) return;
    video.pause();
    video.removeAttribute('src');
    video.load();
  }

  function syncPlayback() {
    if (reducedMotion.matches) {
      showPoster();
    } else if (!inView || document.hidden) {
      video.pause();
    } else if (!failed) {
      if (!video.hasAttribute('src')) {
        const clip = buttons[current].dataset.clip;
        const version = clip === 'space' ? '?v=4' : mediaVersion;
        video.src = 'media/' + clip + '.mp4' + version;
      }
      video.play().catch(() => {
        // A blocked or interrupted play request leaves the current poster or frame visible.
      });
    }
  }

  function selectClip(index) {
    const button = buttons[index];
    buttons[current].setAttribute('aria-pressed', 'false');
    button.setAttribute('aria-pressed', 'true');
    current = index;
    failed = false;
    video.poster = 'media/' + button.dataset.clip + '.jpg' + mediaVersion;
    video.setAttribute('aria-label', button.textContent + ' in aer.');
    showPoster();
    syncPlayback();
  }

  buttons.forEach((button, index) => {
    button.addEventListener('click', () => selectClip(index));
  });
  controls.addEventListener('keydown', event => {
    if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return;
    const index = buttons.indexOf(event.target);
    if (index === -1) return;
    const step = event.key === 'ArrowRight' ? 1 : -1;
    const next = (index + step + buttons.length) % buttons.length;
    event.preventDefault();
    buttons[next].focus();
    selectClip(next);
  });

  video.addEventListener('ended', () => selectClip((current + 1) % buttons.length));
  video.addEventListener('error', () => {
    if (!video.hasAttribute('src') || !video.error) return;
    failed = true;
    showPoster();
  });
  new IntersectionObserver(([entry]) => {
    inView = entry.intersectionRatio >= 0.3;
    syncPlayback();
  }, {threshold: 0.3}).observe(video);
  document.addEventListener('visibilitychange', syncPlayback);
  reducedMotion.addEventListener('change', syncPlayback);
}
try {
  playDemoClips();
} catch (error) {
  console.warn('Demo clips could not initialize.', error);
}

function previewBrowserRecording() {
  const video = $('#browser-recording');
  let visible = false;
  let unavailable = false;

  function showPoster() {
    if (!video.hasAttribute('src')) return;
    video.pause();
    video.removeAttribute('src');
    video.load();
  }

  function syncPlayback() {
    if (reducedMotion.matches) {
      showPoster();
    } else if (!visible || document.hidden) {
      video.pause();
    } else if (!unavailable) {
      if (!video.hasAttribute('src')) video.src = video.dataset.src;
      video.play().catch(() => {
        // Browser autoplay policy can leave the preview on its poster.
      });
    }
  }

  const observer = new IntersectionObserver(([entry]) => {
    visible = entry.intersectionRatio >= 0.3;
    syncPlayback();
  }, {threshold: 0.3});
  observer.observe(video);

  video.addEventListener('error', () => {
    if (!video.hasAttribute('src')) return;
    unavailable = true;
    showPoster();
  });
  document.addEventListener('visibilitychange', syncPlayback);
  reducedMotion.addEventListener('change', syncPlayback);
}
try {
  previewBrowserRecording();
} catch (error) {
  console.warn('Browser recording could not initialize.', error);
}

function initializeRibbon() {
  // A single stroke runs behind the layout. Its final centreline is the straight
  // segment between the two round ends of the measured download button.
  const RIBBON_SCALE = 0.65;
  const ribbonLook = {
    width: {viewportWidth: .17, viewportHeight: .23},
    edge: {color: '#a6b3a9', outset: 4},
    rim: {color: '#ffffff', opacity: .85, outset: 1, x: -.8, y: -1},
    sage: [[0, '#f1f4ee'], [.45, '#c9d3cb'], [.8, '#97a79c'], [1, '#7f9085']],
    lighting: {
      shadow: {color: '#4b5a50', x: .2, y: .26, smooth: [.55, .12], fallback: [
        ['shadow-outer', .59, .0375], ['shadow', .515, .0525],
      ]},
      body: {color: '#f4f7f2', x: -.05, y: -.07, smooth: [.78, .385], fallback: [
        ['body-outer', .84, .035], ['body-mid', .78, .042], ['body', .72, .049],
      ]},
      core: {color: '#ffffff', x: -.12, y: -.16, smooth: [.34, .385], fallback: [
        ['core-outer', .38, .035], ['core', .305, .049],
      ]},
    },
    blur: {minViewportWidth: 700, lowCoreCount: 4, widthStep: 8, minDeviation: 2, scale: .06},
    grain: {opacity: .14, gray: 128, variation: 55},
    pointerOpacity: .7,
  };
  const ribbon = $('#ribbon');
  const ribbonStrokes = ribbon.querySelector('g');
  const curve = $('#curve');
  const curveBody = $('#curve-body');
  const sage = $('#sage');
  const edge = $('#edge');
  const rim = $('#rim');
  const surface = $('#surface');
  const maskShape = $('#maskShape');
  const lit = $('#lit');
  const softLighting = $('#soft');
  const softBlur = $('#softBlur feGaussianBlur');
  const grain = $('#grain');
  const ink = $('#ink');
  const light = $('#light');
  const shine = $('#shine');
  const finalButton = $('#final-download');
  edge.setAttribute('stroke', ribbonLook.edge.color);
  rim.setAttribute('stroke', ribbonLook.rim.color);
  rim.setAttribute('transform', `translate(${ribbonLook.rim.x} ${ribbonLook.rim.y})`);
  ribbon.querySelectorAll('#sage stop').forEach((stop, index) => {
    const [offset, color] = ribbonLook.sage[index];
    stop.setAttribute('offset', offset);
    stop.setAttribute('stop-color', color);
  });
  const lighting = Object.entries(ribbonLook.lighting).flatMap(([id, {color, x, y, smooth, fallback}]) =>
    fallback.map(([layerId, scale, opacity]) => {
      const layer = document.getElementById(layerId);
      layer.setAttribute('stroke', color);
      return {layer, x, y, smooth: layerId === id ? smooth : null, fallback: [scale, opacity]};
    })
  );
  const narrowRibbon = matchMedia(`(width < ${ribbonLook.blur.minViewportWidth}px)`);
  const lowCoreCount = navigator.hardwareConcurrency <= ribbonLook.blur.lowCoreCount;
  const userAgent = navigator.userAgent;
  const usesWebKit = userAgent.includes('AppleWebKit') && !/Chrom(?:e|ium)\//.test(userAgent);
  const softViewport = usesWebKit && !lowCoreCount ? createWebKitLightingViewport() : null;
  const blurLayer = softViewport ?? softLighting;
  let fallbackLighting;
  let lastBlurWidth;

  function createWebKitLightingViewport() {
    // WebKit composites the CSS blur on an SVG viewport inside the ribbon mask.
    const container = document.createElementNS(ribbon.namespaceURI, 'foreignObject');
    container.setAttribute('width', '100%');
    container.setAttribute('height', '100%');
    container.setAttribute('overflow', 'visible');
    const viewport = document.createElementNS(ribbon.namespaceURI, 'svg');
    viewport.classList.add('ribbon-lighting-viewport');
    softLighting.replaceWith(container);
    viewport.append(softLighting);
    container.append(viewport);
    return viewport;
  }

  function drawRibbonLighting(width) {
    const useFallback = narrowRibbon.matches || lowCoreCount;
    const modeChanged = fallbackLighting !== useFallback;
    if (modeChanged) {
      fallbackLighting = useFallback;
      blurLayer.classList.toggle('is-blurred', !useFallback);
    }
    const {widthStep, minDeviation, scale: blurScale} = ribbonLook.blur;
    if (!useFallback && (lastBlurWidth === undefined || Math.abs(width - lastBlurWidth) > widthStep)) {
      const stdDeviation = Math.max(minDeviation, width * blurScale);
      if (softViewport) softViewport.style.setProperty('--soft-radius', `${stdDeviation}px`);
      else softBlur.setAttribute('stdDeviation', stdDeviation);
      lastBlurWidth = width;
    }
    for (const {layer, x, y, smooth, fallback} of lighting) {
      const appearance = useFallback ? fallback : smooth;
      if (modeChanged) layer.style.display = appearance ? '' : 'none';
      if (!appearance) continue;
      const [scale, opacity] = appearance;
      if (modeChanged) layer.setAttribute('opacity', opacity);
      layer.setAttribute('stroke-width', width * scale);
      layer.setAttribute('transform', `translate(${width * x} ${width * y})`);
    }
  }

  function createRibbonGrain() {
    const image = $('#noiseImg');
    const canvas = document.createElement('canvas');
    canvas.width = Number(image.getAttribute('width'));
    canvas.height = Number(image.getAttribute('height'));
    const context = canvas.getContext('2d');
    if (!context) return;
    const pixels = context.createImageData(canvas.width, canvas.height);
    const {gray, variation} = ribbonLook.grain;
    for (let i = 0; i < pixels.data.length; i += 4) {
      const shade = gray + (Math.random() * 2 - 1) * variation;
      pixels.data[i] = pixels.data[i + 1] = pixels.data[i + 2] = shade;
      pixels.data[i + 3] = 255;
    }
    context.putImageData(pixels, 0, 0);
    image.setAttribute('href', canvas.toDataURL());
  }
  let grainReady = false;
  let gradientViewport = '';

  const clamp = value => Math.max(0, Math.min(1, value));
  const mix = (a,b,t) => a + (b-a)*t;
  const ease = value => value*value*(3-2*value);
  const easeInOut = value => value < .5 ? 4 * value ** 3 : 1 - (2 - 2 * value) ** 3 / 2;
  let frame = 0;
  let pointer = null;
  let introStart;
  let introDone = false;
  let shortIntro;
  let scrollSmooth;

  function extendRibbonEnd([x, y], [neighborX, neighborY], fallbackX, {w, h, padding, tail, release}) {
    const dx = x - neighborX, dy = y - neighborY;
    const tangentLength = Math.hypot(dx, dy);
    const unitX = tangentLength ? dx / tangentLength : fallbackX;
    const unitY = dy / (tangentLength || 1);
    const exitX = unitX ? ((unitX < 0 ? -padding : w + padding) - x) / unitX : Infinity;
    const exitY = unitY ? ((unitY < 0 ? -padding : h + padding) - y) / unitY : Infinity;
    const length = Math.max(tail, Math.min(exitX, exitY) * release);
    return {point: [x + length * unitX, y + length * unitY], length};
  }

  function drawRibbonPath(points, w, h, width, dock, compact) {
    const format = ([x, y]) => `${x.toFixed(2)} ${y.toFixed(2)}`;
    const start = format(points[0]);
    const controls = points.slice(1).map(format).join(' ');
    const body = `M ${start} C ${controls}`;
    const bodyChanged = curveBody.getAttribute('d') !== body;
    if (bodyChanged && (!compact || !introDone || (dock > 0 && dock < 1))) {
      curveBody.setAttribute('d', body);
    }
    if (compact) {
      // Anchor the gradient to the viewport so scrolling does not measure the SVG path.
      const viewport = `scale(${w} ${h})`;
      if (gradientViewport !== viewport) {
        sage.setAttribute('gradientTransform', viewport);
        gradientViewport = viewport;
      }
    } else if (bodyChanged || gradientViewport) {
      const box = curveBody.getBBox();
      sage.setAttribute('gradientTransform', `matrix(${box.width} 0 0 ${box.height} ${box.x} ${box.y})`);
      gradientViewport = '';
    }

    let path = body;
    let leadingLength = 0, trailingLength = 0;
    if (dock < 1) {
      const undocked = 1 - dock;
      const extension = {
        w, h, padding: width / 2 + 12,
        tail: (Math.hypot(w, h) + width) * undocked,
        // Retract the extensions into the button during the last 2% of docking.
        release: clamp(undocked / .02),
      };
      const tailStart = extendRibbonEnd(points[0], points[1], -1, extension);
      const tailEnd = extendRibbonEnd(points[9], points[8], 1, extension);
      path = `M ${format(tailStart.point)} L ${start} C ${controls} L ${format(tailEnd.point)}`;
      leadingLength = tailStart.length;
      trailingLength = tailEnd.length;
    }
    if (curve.getAttribute('d') !== path) curve.setAttribute('d', path);
    return [leadingLength, trailingLength];
  }

  function drawRibbonStroke(dock, leadingLength, trailingLength, reveal) {
    const docking = dock > 0 && dock < 1;
    if (!introDone || docking) {
      const bodyLength = curveBody.getTotalLength();
      const length = leadingLength + bodyLength + trailingLength || 1;
      // Use one dash for both the timed reveal and the retracting ends.
      const trim = docking ? 1 - (1 - dock) ** 2 : 0;
      const start = leadingLength * trim;
      const span = length - (leadingLength + trailingLength) * trim;
      // On the first screen the extra lead-in is already outside the viewport.
      const visible = !introDone && dock === 0
        ? leadingLength + bodyLength * reveal
        : span * reveal;
      ribbonStrokes.setAttribute('stroke-dasharray', `${Math.max(0, visible) / length} 2`);
      ribbonStrokes.setAttribute('stroke-dashoffset', -start / length);
    } else if (ribbonStrokes.hasAttribute('stroke-dasharray')) {
      ribbonStrokes.removeAttribute('stroke-dasharray');
      ribbonStrokes.removeAttribute('stroke-dashoffset');
    }

    // The ribbon supplies the button's silhouette as the label appears on it.
    const labelOpacity = ease(clamp((dock - .88) / .10)) * ease(clamp((reveal - .8) / .2));
    const usesRibbonButton = !reducedMotion.matches;
    finalButton.classList.toggle('is-ribbon-button', usesRibbonButton);
    finalButton.style.setProperty('--ribbon-label-opacity', labelOpacity);
    finalButton.style.pointerEvents = usesRibbonButton && labelOpacity === 0 ? 'none' : '';
  }

  function drawRibbon(now = performance.now()) {
    frame = 0;
    const scroll = scrollY;
    const staticMotion = reducedMotion.matches;
    const compact = narrowRibbon.matches;
    if (introStart === undefined) {
      introStart = now;
      shortIntro = scroll > 40;
      scrollSmooth = scroll;
    }
    const scrollDelta = scroll - scrollSmooth;
    const catchingUp = !staticMotion && !compact && Math.abs(scrollDelta) >= .5;
    scrollSmooth = catchingUp ? scrollSmooth + scrollDelta * .14 : scroll;
    const intro = introDone || staticMotion ? 1 : clamp((now - introStart) / (shortIntro ? 900 : 2200));
    introDone = intro === 1;
    const easeOut = 1 - (1 - intro) ** 3;
    const reveal = shortIntro ? .8 + .2 * easeOut : easeInOut(intro);
    const w = ribbon.clientWidth, h = ribbon.clientHeight;
    const box = finalButton.getBoundingClientRect();
    const soft = v => .5*v + .5*ease(v);
    const dockStart = Math.max(1, box.top + scroll - h*.95);
    const travel = staticMotion ? 0 : soft(clamp(scrollSmooth / dockStart));
    const dock = staticMotion ? 0 : soft(clamp((h*.95 - box.top) / (h*.5)));
    const baseWidth = Math.min(w * ribbonLook.width.viewportWidth, h * ribbonLook.width.viewportHeight) * RIBBON_SCALE;
    const width = mix(baseWidth*(1-.42*travel),box.height,dock);
    const y = box.top + box.height/2;
    const left = box.left + box.height/2, right = box.right - box.height/2;
    const verticalDock = dock + dock * dock * (1 - dock);
    // Ascending sweep, folded bend, and outgoing tail.
    const hero = [[.12,1.26],[.24,.70],[.40,.15],[.64,.20],[.83,.23],[.84,.83],[1.04,.68],[1.12,.64],[1.15,.54],[1.20,.44]];
    const side = [[-.14,.03],[.05,.03],[.01,.69],[.22,.79],[.44,.91],[.68,.07],[.89,.15],[1.02,.20],[.96,.76],[1.12,.99]];
    const points = hero.map(([hx,hy], i) => {
      const x = mix(hx,side[i][0],travel)*w;
      const cy = mix(hy,side[i][1],travel)*h;
      return [mix(x,mix(left,right,i/9),dock), mix(cy,y,verticalDock)];
    });
    const [leadingLength, trailingLength] = drawRibbonPath(points, w, h, width, dock, compact);
    drawRibbonStroke(dock, leadingLength, trailingLength, reveal);
    const undocked = 1 - dock;
    edge.setAttribute('stroke-width', width + mix(ribbonLook.edge.outset, 0, dock));
    rim.setAttribute('stroke-width', width + ribbonLook.rim.outset);
    rim.style.opacity = ribbonLook.rim.opacity * undocked;
    surface.setAttribute('stroke-width', width);
    ink.setAttribute('stroke-width', width);
    ink.style.opacity = dock;
    if (!compact) {
      if (!grainReady) {
        createRibbonGrain();
        grainReady = true;
      }
      maskShape.setAttribute('stroke-width', width);
      lit.style.opacity = undocked;
      drawRibbonLighting(width);
      grain.setAttribute('stroke-width', width);
      grain.style.opacity = ribbonLook.grain.opacity * undocked;
      light.setAttribute('stroke-width', width);
      if (pointer) {
        shine.setAttribute('cx', pointer.x);
        shine.setAttribute('cy', pointer.y);
      }
      shine.setAttribute('r', Math.max(64, baseWidth * .85));
      light.style.opacity = pointer && !staticMotion ? ribbonLook.pointerOpacity * undocked : 0;
    }
    ribbon.style.opacity = staticMotion ? clamp(1-scroll/h) : shortIntro ? easeOut : ease(clamp(intro * 4));
    if (!introDone || catchingUp) scheduleRibbon();
  }
  function scheduleRibbon() {
    if (!frame) frame = requestAnimationFrame(drawRibbon);
  }
  if (document.readyState === 'complete') scheduleRibbon();
  else document.addEventListener('DOMContentLoaded',scheduleRibbon,{once:true});
  window.addEventListener('scroll',scheduleRibbon,{passive:true});
  window.addEventListener('resize',scheduleRibbon);
  new ResizeObserver(scheduleRibbon).observe(document.body);
  reducedMotion.addEventListener('change',scheduleRibbon);
  document.addEventListener('pointermove',event => {
    if (narrowRibbon.matches || event.pointerType === 'touch') return;
    pointer = {x:event.clientX,y:event.clientY};
    scheduleRibbon();
  });
  document.documentElement.addEventListener('pointerleave',() => { pointer=null; scheduleRibbon(); });
}

try {
  initializeRibbon();
} catch (error) {
  console.warn('Ribbon could not initialize.', error);
}
