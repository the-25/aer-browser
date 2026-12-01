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
  const mediaVersion = '?v=3';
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
        const version = clip === 'space' ? '?v=5' : mediaVersion;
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
  const ribbonLook = {
    width: {scale: .65, viewportWidth: .17, viewportHeight: .23, travelTaper: .42},
    physics: {
      stiffness: 155, damping: 17, tailLag: .14, tailStretch: .68, overshoot: .035,
      velocitySmoothing: .085, velocityScale: 2.4, restDistance: .5, restSpeed: 3,
      maxFrameGap: .12, resumeStep: 1 / 60,
    },
    twist: {
      turns: 4, samplesPerCurve: 24, amount: .10, speedAmount: .24, scrollPhase: .25,
      velocityPhase: .19, endFade: .08, clipPadding: 2, faceWidth: .28, faceOpacity: .40,
    },
    crossing: {width: .18, maxWidth: 170, switchTravel: .5, edgeBlend: .085, fadeHeight: .22},
    dock: {start: .95, length: .5, settle: .34, tailRelease: .02, labelStart: .88, labelFade: .10},
    intro: {reloadAt: 40, shortDuration: 900, duration: 2200, shortReveal: .8, opacityRange: .25},
    pointer: {opacity: .7, minRadius: 64, radiusScale: .85},
    padding: 12,
    hero: [[.12,1.26],[.24,.70],[.40,.15],[.64,.20],[.83,.23],[.84,.83],[1.04,.68],[1.12,.64],[1.15,.54],[1.20,.44]],
    side: [[-.14,.03],[.05,.03],[.01,.69],[.22,.79],[.44,.91],[.68,.07],[.89,.15],[1.02,.20],[.96,.76],[1.12,.99]],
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
  };
  const ribbon = $('#ribbon');
  const ribbonStrokes = $('#ribbon-strokes');
  const frontRibbon = $('#ribbon-front');
  const frontStrokes = $('#ribbon-front-strokes');
  const frontSurface = $('#ribbon-front-surface');
  const crossing = $('#ribbon-crossing');
  const crossingFade = $('#ribbon-crossing-fade');
  const contour = $('#ribbon-contour path');
  const face = $('#ribbon-face');
  const demoWindow = $('.demo-clip-window');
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
  let lightingWidth;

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
    const widthBucket = Math.max(widthStep, Math.round(width / widthStep) * widthStep);
    if (!modeChanged && widthBucket === lightingWidth) return;
    lightingWidth = widthBucket;
    if (!useFallback) {
      const stdDeviation = Math.max(minDeviation, widthBucket * blurScale);
      if (softViewport) softViewport.style.setProperty('--soft-radius', `${stdDeviation}px`);
      else softBlur.setAttribute('stdDeviation', stdDeviation);
    }
    for (const {layer, x, y, smooth, fallback} of lighting) {
      const appearance = useFallback ? fallback : smooth;
      if (modeChanged) layer.style.display = appearance ? '' : 'none';
      if (!appearance) continue;
      const [scale, opacity] = appearance;
      if (modeChanged) layer.setAttribute('opacity', opacity);
      layer.setAttribute('stroke-width', widthBucket * scale);
      layer.setAttribute('transform', `translate(${widthBucket * x} ${widthBucket * y})`);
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

  const clamp = (value, min = 0, max = 1) => Math.max(min, Math.min(max, value));
  const mix = (a,b,t) => a + (b-a)*t;
  const ease = value => value*value*(3-2*value);
  const easeInOut = value => value < .5 ? 4 * value ** 3 : 1 - (2 - 2 * value) ** 3 / 2;
  let frame = 0;
  let pointer = null;
  let introStart;
  let introDone = false;
  let shortIntro;
  const head = {position: 0, velocity: 0};
  const tail = {position: 0, velocity: 0};
  const {physics} = ribbonLook;
  const decay = physics.damping / 2;
  const frequency = Math.sqrt(Math.abs(physics.stiffness - decay ** 2));
  const oscillates = physics.stiffness > decay ** 2;
  const tailRate = 1 / (1 + physics.stiffness * physics.tailLag / physics.damping);
  let lastFrame;
  let lastScroll;
  let scrollVelocity = 0;
  let twisting = false;
  let demoRevealing = false;

  function stepSpring(spring, target, dt) {
    // Closed-form damped spring, with a constant scroll target for this interval.
    const offset = spring.position - target;
    const envelope = Math.exp(-decay * dt);
    const angle = frequency * dt;
    const cos = oscillates ? Math.cos(angle) : Math.cosh(angle);
    const sin = frequency ? (oscillates ? Math.sin(angle) : Math.sinh(angle)) / frequency : dt;
    const velocity = spring.velocity;
    spring.position = target + envelope * (offset * cos + (velocity + decay * offset) * sin);
    spring.velocity = envelope * (velocity * cos - (decay * velocity + physics.stiffness * offset) * sin);
    if (Math.abs(spring.position - target) >= physics.restDistance ||
        Math.abs(spring.velocity) >= physics.restSpeed) return true;
    spring.position = target;
    spring.velocity = 0;
    return false;
  }

  function updateScroll(scroll, now, height, staticMotion, compact) {
    if (lastFrame === undefined || staticMotion) {
      head.position = tail.position = scroll;
      head.velocity = tail.velocity = scrollVelocity = 0;
      lastFrame = now;
      lastScroll = scroll;
      return false;
    }
    const elapsed = (now - lastFrame) / 1000;
    const dt = elapsed > physics.maxFrameGap || elapsed <= 0 ? physics.resumeStep : elapsed;
    const speed = clamp((scroll - lastScroll) / (dt * height * physics.velocityScale), -1, 1);
    scrollVelocity = mix(speed, scrollVelocity, Math.exp(-dt / physics.velocitySmoothing));
    if (Math.abs(scrollVelocity) < physics.restSpeed / (height * physics.velocityScale)) scrollVelocity = 0;
    lastFrame = now;
    lastScroll = scroll;
    const headMoving = stepSpring(head, scroll, dt);
    const tailMoving = !compact && stepSpring(tail, scroll, dt * tailRate);
    if (compact) {
      tail.position = head.position;
      tail.velocity = head.velocity;
    }
    return headMoving || tailMoving || scrollVelocity !== 0;
  }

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

  const format = ([x, y]) => `${x.toFixed(2)} ${y.toFixed(2)}`;

  function drawRibbonPath(points, w, h, width, dock, compact) {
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
    let tailStart, tailEnd;
    if (dock < 1) {
      const undocked = 1 - dock;
      const extension = {
        w, h, padding: width / 2 + ribbonLook.padding,
        tail: (Math.hypot(w, h) + width) * undocked,
        release: clamp(undocked / ribbonLook.dock.tailRelease),
      };
      tailStart = extendRibbonEnd(points[0], points[1], -1, extension);
      tailEnd = extendRibbonEnd(points[9], points[8], 1, extension);
      path = `M ${format(tailStart.point)} L ${start} C ${controls} L ${format(tailEnd.point)}`;
    }
    if (curve.getAttribute('d') !== path) curve.setAttribute('d', path);
    return [tailStart, tailEnd];
  }

  function sampleRibbon(points) {
    const samples = [points[0]];
    const steps = ribbonLook.twist.samplesPerCurve;
    for (let i = 0; i + 3 < points.length; i += 3) {
      const [a, b, c, d] = points.slice(i, i + 4);
      for (let step = 1; step <= steps; step++) {
        const t = step / steps, u = 1 - t;
        const weights = [u ** 3, 3 * t * u * u, 3 * t * t * u, t ** 3];
        samples.push([
          a[0]*weights[0] + b[0]*weights[1] + c[0]*weights[2] + d[0]*weights[3],
          a[1]*weights[0] + b[1]*weights[1] + c[1]*weights[2] + d[1]*weights[3],
        ]);
      }
    }
    return samples;
  }

  function drawRibbonTwist(points, tailStart, tailEnd, width, phase, speed, blend) {
    const active = blend > 0;
    if (twisting !== active) {
      twisting = active;
      for (const layer of [ribbonStrokes, frontStrokes]) {
        if (active) layer.setAttribute('clip-path', 'url(#ribbon-contour)');
        else layer.removeAttribute('clip-path');
      }
    }
    face.setAttribute('opacity', blend * ribbonLook.twist.faceOpacity);
    if (!active) return;

    const {turns, amount, speedAmount, endFade, clipPadding, faceWidth} = ribbonLook.twist;
    const samples = sampleRibbon(points);
    const distances = [0];
    for (let i = 1; i < samples.length; i++) {
      distances.push(distances[i - 1] + Math.hypot(
        samples[i][0] - samples[i - 1][0], samples[i][1] - samples[i - 1][1]));
    }
    const length = distances.at(-1) || 1;
    const left = [], right = [], faceOuter = [], faceInner = [];
    const outerRadius = (width + ribbonLook.edge.outset) / 2 + clipPadding;
    const amplitude = (amount + speedAmount * speed) * blend;
    const edgePoint = ({x, y, nx, ny}, offset) => format([x + nx * offset, y + ny * offset]);
    const addEdges = (sample, radius) => {
      left.push(edgePoint(sample, radius));
      right.push(edgePoint(sample, -radius));
    };
    for (let i = 0; i < samples.length; i++) {
      const [x, y] = samples[i];
      const [ax, ay] = samples[Math.max(0, i - 1)];
      const [bx, by] = samples[Math.min(samples.length - 1, i + 1)];
      const dx = bx - ax, dy = by - ay;
      const tangent = Math.hypot(dx, dy) || 1;
      const nx = -dy / tangent, ny = dx / tangent;
      const progress = distances[i] / length;
      const angle = 2 * Math.PI * (turns * progress - phase);
      const endWeight = ease(clamp(Math.min(progress, 1 - progress) / endFade));
      const fold = ((1 + Math.cos(angle)) / 2) ** 2 * endWeight;
      const radius = mix(outerRadius, width / 2, blend * fold) - width * .5 * amplitude * fold;
      if (i === 0) {
        addEdges({x: tailStart.point[0] - ny * outerRadius,
          y: tailStart.point[1] + nx * outerRadius, nx, ny}, outerRadius);
      }
      addEdges({x, y, nx, ny}, radius);
      const glint = width * faceWidth * fold * (.65 + .35 * Math.sin(angle));
      const brightEdge = Math.min(radius, width / 2);
      faceOuter.push(edgePoint({x, y, nx, ny}, brightEdge));
      faceInner.push(edgePoint({x, y, nx, ny}, brightEdge - glint));
      if (i === samples.length - 1) {
        addEdges({x: tailEnd.point[0] + ny * outerRadius,
          y: tailEnd.point[1] - nx * outerRadius, nx, ny}, outerRadius);
      }
    }
    const polygon = (a, b) => `M ${a.join(' L ')} L ${b.reverse().join(' L ')} Z`;
    contour.setAttribute('d', polygon(left, right));
    face.setAttribute('d', polygon(faceOuter, faceInner));
  }

  function drawRibbonCrossing(box, travel, width, height, opacity) {
    const look = ribbonLook.crossing;
    const split = look.switchTravel;
    const left = travel >= split;
    const intersect = box ? Math.min(box.bottom, height) - Math.max(box.top, 0) : 0;
    const strength = opacity * ease(clamp(intersect / (height * look.fadeHeight))) *
      ease(clamp(Math.abs(travel - split) / look.edgeBlend));
    frontRibbon.toggleAttribute('hidden', strength === 0);
    if (!strength) return;
    const span = Math.min(box.width * look.width, look.maxWidth);
    crossing.setAttribute('x', left ? box.left : box.right - span);
    crossing.setAttribute('y', box.top);
    crossing.setAttribute('width', span);
    crossing.setAttribute('height', box.height);
    if (left) crossingFade.removeAttribute('gradientTransform');
    else crossingFade.setAttribute('gradientTransform', 'translate(1 0) scale(-1 1)');
    frontSurface.setAttribute('stroke-width', width);
    frontRibbon.style.opacity = strength;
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
    const {labelStart, labelFade} = ribbonLook.dock;
    const {shortReveal} = ribbonLook.intro;
    const labelOpacity = ease(clamp((dock - labelStart) / labelFade)) *
      ease(clamp((reveal - shortReveal) / (1 - shortReveal)));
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
    const w = ribbon.clientWidth, h = ribbon.clientHeight;
    if (!w || !h) return;
    const box = finalButton.getBoundingClientRect();
    const introLook = ribbonLook.intro;
    if (introStart === undefined) {
      introStart = now;
      shortIntro = scroll > introLook.reloadAt;
    }
    const moving = updateScroll(scroll, now, h, staticMotion, compact);
    const duration = shortIntro ? introLook.shortDuration : introLook.duration;
    const intro = introDone || staticMotion ? 1 : clamp((now - introStart) / duration);
    introDone = intro === 1;
    const demoBox = !compact && !staticMotion && introDone && demoWindow.classList.contains('is-in')
      ? demoWindow.getBoundingClientRect() : null;
    const easeOut = 1 - (1 - intro) ** 3;
    const reveal = shortIntro ? mix(introLook.shortReveal, 1, easeOut) : easeInOut(intro);
    const soft = v => .5*v + .5*ease(v);
    const dockLook = ribbonLook.dock;
    const dockStart = Math.max(1, box.top + scroll - h * dockLook.start);
    const dock = staticMotion ? 0 : soft(clamp((h * dockLook.start - box.top) / (h * dockLook.length)));
    const settle = ease(clamp(dock / dockLook.settle));
    const travelFor = position => staticMotion ? 0 : soft(clamp(mix(position, scroll, settle) / dockStart,
      -physics.overshoot, 1 + physics.overshoot));
    const travel = travelFor(head.position);
    const tailTravel = travelFor(tail.position);
    const speed = staticMotion ? 0 : Math.abs(scrollVelocity) * (1 - settle);
    const widthLook = ribbonLook.width;
    const baseWidth = Math.min(w * widthLook.viewportWidth, h * widthLook.viewportHeight) * widthLook.scale;
    const width = mix(baseWidth * (1 - widthLook.travelTaper * travel), box.height, dock);
    const y = box.top + box.height/2;
    const left = box.left + box.height/2, right = box.right - box.height/2;
    const verticalDock = dock + dock * dock * (1 - dock);
    const {hero, side} = ribbonLook;
    const points = hero.map(([hx, hy], i) => {
      const progress = i / (hero.length - 1);
      const pointTravel = mix(tailTravel, travel, progress);
      const x = mix(hx, side[i][0], pointTravel) * w;
      const cy = mix(hy, side[i][1], pointTravel) * h;
      return [mix(x, mix(left, right, progress), dock), mix(cy, y, verticalDock)];
    });
    const dx = points[0][0] - points[1][0], dy = points[0][1] - points[1][1];
    const stretch = width * physics.tailStretch * speed / (Math.hypot(dx, dy) || 1);
    for (let i = 0; i < 3; i++) {
      const weight = stretch * ((3 - i) / 3) ** 2;
      points[i][0] += dx * weight;
      points[i][1] += dy * weight;
    }
    const [tailStart, tailEnd] = drawRibbonPath(points, w, h, width, dock, compact);
    drawRibbonStroke(dock, tailStart?.length ?? 0, tailEnd?.length ?? 0, reveal);
    const phase = scroll / h * ribbonLook.twist.scrollPhase + scrollVelocity * ribbonLook.twist.velocityPhase;
    const twistBlend = compact || staticMotion ? 0 : (1 - settle) * ease(clamp((reveal - introLook.shortReveal) / (1 - introLook.shortReveal)));
    drawRibbonTwist(points, tailStart, tailEnd, width, phase, speed, twistBlend);
    drawRibbonCrossing(demoBox, travel, width, h, 1 - settle);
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
      const {minRadius, radiusScale, opacity} = ribbonLook.pointer;
      shine.setAttribute('r', Math.max(minRadius, baseWidth * radiusScale));
      light.style.opacity = pointer && !staticMotion ? opacity * undocked : 0;
    }
    ribbon.style.opacity = staticMotion ? clamp(1-scroll/h) : shortIntro ? easeOut : ease(clamp(intro / introLook.opacityRange));
    if (!introDone || moving || demoRevealing) scheduleRibbon();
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
  for (const name of ['transitionrun', 'transitionend', 'transitioncancel']) {
    demoWindow.addEventListener(name, event => {
      if (event.target !== demoWindow || event.propertyName !== 'transform') return;
      demoRevealing = event.type === 'transitionrun';
      scheduleRibbon();
    });
  }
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
