'use strict';

(() => {
  const look = {
    introMs: 1650,
    releaseStart: .47,
    releaseEnd: .17,
    arrivalStart: .88,
    arrivalMs: 980,
    spread: 1,
    grains: {wide: 420, narrow: 132},
  };

  const upper = document.querySelector('.hero .download');
  const lower = document.querySelector('#final-download');
  const motion = matchMedia('(prefers-reduced-motion: reduce)');
  const canvas = document.createElement('canvas');
  canvas.className = 'download-particles';
  canvas.setAttribute('aria-hidden', 'true');
  const pen = canvas.getContext('2d');
  if (!upper || !lower || !pen || !CSS.supports('clip-path', 'polygon(0 0, 100% 0, 0 100%)')) return;

  // Sample the same irregular edge for the HTML mask and for each grain.
  const edgeProfile = [0, -.2, .28, -.66, -.15, .55, .28, .94, .52, -.24, -.8, -.23, 0];
  const groups = [
    {side: -.54, depth: -.56, turn: -.36},
    {side: .22, depth: .03, turn: .28},
    {side: .54, depth: .51, turn: -.21},
    {side: -.1, depth: 1, turn: .5},
  ];
  const clamp = (x, min = 0, max = 1) => Math.min(max, Math.max(min, x));
  const mix = (a, b, t) => a + (b - a) * t;
  const smooth = (a, b, x) => {
    const t = clamp((x - a) / (b - a));
    return t * t * (3 - 2 * t);
  };

  const demo = document.querySelector('#demo');
  const clips = document.querySelector('.demo-clip-window');
  const recording = document.querySelector('.recording-window');
  const protectedElements = [...document.querySelectorAll(
    '.hero .hint, .checksum, .demo-clips button, .demo-clip-window, .recording-window'
  )];
  const protectedText = [...document.querySelectorAll(
    '.beta-warning, .note, #demo .lead, .demo-features h3, .demo-features p, .reveal-word'
  )];
  const buttons = [upper, lower];
  const ink = getComputedStyle(upper).backgroundColor;
  let geometry;
  let frame = 0;
  let dirty = true;
  let ready = false;
  let failed = false;
  let introStart;
  let allowIntro = !location.hash && performance.getEntriesByType('navigation')[0]?.type !== 'back_forward';
  let arrival = 0;
  let assembling = false;
  let previousTime;
  // Stable samples laid across the measured capsule. The same seeds are used at every size.
  const seeds = [];
  let seed = 43;
  function random() {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed / 4294967296;
  }

  for (let i = 0; i < look.grains.wide; i++) {
    seeds.push({
      u: random(), v: random(), lateral: 2 * random() - 1, along: 2 * random() - 1,
      size: .74 + Math.pow(random(), 1.65) * 2.45, angle: random() * Math.PI,
      group: groups[i % groups.length],
    });
  }

  function layoutBox(element) {
    // Offset geometry excludes the existing heading/video reveal transforms.
    const rect = element.getBoundingClientRect();
    let top = 0;
    for (let node = element; node; node = node.offsetParent) top += node.offsetTop;
    const side = (rect.width - element.offsetWidth) / 2;
    return {left: rect.left + side, right: rect.right - side, top, bottom: top + element.offsetHeight};
  }

  function textBoxes(element) {
    if (element.classList.contains('reveal-word')) return [layoutBox(element)];
    const range = document.createRange();
    range.selectNodeContents(element);
    const offset = layoutBox(element).top - element.getBoundingClientRect().top;
    return [...range.getClientRects()].map(rect => ({
      left: rect.left, right: rect.right, top: rect.top + offset, bottom: rect.bottom + offset,
    }));
  }

  function buttonBox(element) {
    const rect = element.getBoundingClientRect();
    const top = rect.top + scrollY;
    return {
      left: rect.left, right: rect.right, top, bottom: top + rect.height,
      width: rect.width, height: rect.height, center: top + rect.height / 2,
    };
  }

  function measure() {
    const width = document.documentElement.clientWidth;
    const height = innerHeight;
    const scale = Math.min(devicePixelRatio || 1, width * height > 1700000 ? 1.5 : 2);
    canvas.width = Math.round(width * scale);
    canvas.height = Math.round(height * scale);
    pen.setTransform(scale, 0, 0, scale, 0, 0);
    pen.fillStyle = ink;
    const from = buttonBox(upper);
    const to = buttonBox(lower);
    const arrow = lower.querySelector('[aria-hidden]');
    to.arrowShift = to.height / 2 - arrow.offsetLeft - arrow.offsetWidth / 2;
    const clip = layoutBox(clips);
    const maxScroll = document.documentElement.scrollHeight - height;
    geometry = {
      width, height, from, to,
      releaseAt: Math.max(24, from.center - height * look.releaseStart),
      releasedAt: from.center - height * look.releaseEnd,
      arriveAt: Math.min(to.center - height * look.arrivalStart, maxScroll - 24),
      narrow: width < 720,
      firstGutter: width - clip.right,
      protectedBoxes: [...protectedElements.map(layoutBox), ...protectedText.flatMap(textBoxes)],
    };
    dirty = false;
  }

  function capsuleX(grain, box) {
    const radius = box.height / 2;
    const y = (grain.v * 2 - 1) * radius;
    const inset = (radius - Math.sqrt(radius * radius - y * y)) / box.width;
    return mix(inset, 1 - inset, grain.u);
  }

  function edgeValue(v) {
    const index = v * (edgeProfile.length - 1);
    const low = Math.floor(index);
    return mix(edgeProfile[low], edgeProfile[Math.min(low + 1, edgeProfile.length - 1)], index - low);
  }

  function maskShape(left, right, roughness) {
    const polygon = [];
    const count = edgeProfile.length - 1;
    const leftRough = left > 0 || left === right ? roughness : 0;
    const rightRough = right < 1 ? roughness : 0;
    for (let i = 0; i <= count; i++) {
      polygon.push(`${((left + edgeProfile[i] * leftRough) * 100).toFixed(2)}% ${100 * i / count}%`);
    }
    for (let i = count; i >= 0; i--) {
      polygon.push(`${((right + edgeProfile[i] * rightRough) * 100).toFixed(2)}% ${100 * i / count}%`);
    }
    return `polygon(${polygon.join(',')})`;
  }

  function setMask(button, left, right, roughness) {
    if (left <= 0 && right >= 1) {
      button.classList.remove('is-fragmented');
      button.style.removeProperty('--download-mask');
    } else {
      button.style.setProperty('--download-mask', maskShape(left, Math.max(left, right), roughness));
      button.classList.add('is-fragmented');
    }
  }

  function clearOfContent(x, y, scroll) {
    const docY = y + scroll;
    return !geometry.protectedBoxes.some(box =>
      docY > box.top - 5 && docY < box.bottom + 5 && x > box.left - 3 && x < box.right + 3);
  }

  function onButtonFace(x, y, box, scroll, left, right, roughness) {
    const u = (x - box.left) / box.width;
    const v = (y + scroll - box.top) / box.height;
    if (u <= 0 || u >= 1 || v <= 0 || v >= 1) return false;
    const edge = edgeValue(v) * roughness;
    const leftEdge = left > 0 ? left + edge : left;
    const rightEdge = right < 1 ? right + edge : right;
    const inset = capsuleX({u: 0, v}, box);
    return u > Math.max(leftEdge, inset) && u < Math.min(rightEdge, 1 - inset);
  }

  function drawGrain(x, y, grain, scale, tilt) {
    const radius = grain.size * scale * .5;
    const dx = Math.cos(grain.angle + tilt) * radius;
    const dy = Math.sin(grain.angle + tilt) * radius;
    pen.moveTo(x + dx - dy * .66, y + dy + dx * .66);
    pen.lineTo(x + dx + dy * .66, y + dy - dx * .66);
    pen.lineTo(x - dx + dy * .66, y - dy - dx * .66);
    pen.lineTo(x - dx - dy * .66, y - dy + dx * .66);
    pen.closePath();
  }

  function render(now) {
    frame = 0;
    if (motion.matches || document.hidden || !ready || failed) return;
    if (dirty || geometry?.width !== document.documentElement.clientWidth || geometry?.height !== innerHeight) measure();

    const {width, height, from, to, narrow, releaseAt, releasedAt, arriveAt} = geometry;
    const scroll = Math.max(0, scrollY);
    const firstFrame = previousTime === undefined;
    const elapsed = firstFrame ? 0 : clamp(now - previousTime, 0, 60);
    previousTime = now;
    if (scroll >= arriveAt) assembling = true;
    if (scroll < arriveAt - height * .12) assembling = false;
    // Restored pages open in place. During navigation the edge has its own clock.
    if (firstFrame) arrival = Number(assembling);
    else arrival = clamp(arrival + (assembling ? 1 : -1) * elapsed / look.arrivalMs);

    if (allowIntro) {
      if (scroll < 8 && !location.hash) introStart = now;
      allowIntro = false;
    }
    if (scroll > releasedAt || location.hash) introStart = undefined;
    const intro = introStart === undefined ? 1 : clamp((now - introStart) / look.introMs);
    const entrance = smooth(.11, .96, intro);
    const introLeft = mix(.43, -.04, 1 - Math.pow(1 - entrance, 1.45));
    const introRight = mix(.43, 1.04, 1 - Math.pow(1 - entrance, 1.45));
    const release = clamp((scroll - releaseAt) / (releasedAt - releaseAt));
    const tear = mix(1, 0, release);
    const expand = smooth(.40, 1, arrival);
    const circleInset = to.height / 2 * (1 - smooth(0, .17, arrival));
    const visibleWidth = mix(to.height, to.width, expand);
    const seam = visibleWidth / to.width;
    const upperRough = 7 / from.width * Math.max(Math.sin(Math.PI * release), Math.sin(Math.PI * entrance));


    setMask(upper, introLeft <= 0 ? 0 : introLeft, Math.min(1, tear, introRight), upperRough);
    lower.classList.toggle('is-fragmented', arrival < 1);
    lower.style.setProperty('--download-mask',
      `inset(${circleInset}px ${to.width - visibleWidth + circleInset}px ${circleInset}px ${circleInset}px round 999px)`);
    lower.style.setProperty('--arrow-shift', `${to.arrowShift * (1 - expand)}px`);
    lower.style.setProperty('--label-opacity', smooth(.40, .54, arrival));
    pen.clearRect(0, 0, width, height);

    const atEntrance = intro < 1 || (release > 0 && release < 1);
    const atFinish = arrival > 0 && arrival < 1;
    if (atEntrance || atFinish) {
      const focus = buttons.find(button => button.matches(':focus-visible'));
      const focusBox = focus ? buttonBox(focus) : null;
      const count = Math.round(mix(look.grains.narrow, look.grains.wide,
        smooth(14, 96, geometry.firstGutter)));
      const room = look.spread;


      pen.beginPath();
      for (let i = 0; i < count; i++) {
        const grain = seeds[i];
        const group = grain.group;
        const u = capsuleX(grain, from);
        const v = grain.v;
        const sourceX = from.left + u * from.width;
        const sourceY = from.top - scroll + v * from.height;
        const edge = edgeValue(v);
        const detach = u - (tear + upperRough * edge);
        const introEdge = upperRough * edge;
        const inEntrance = u >= introLeft + introEdge && u <= introRight + introEdge;
        if (detach <= 0 && inEntrance) continue;

        const delay = (grain.along + 1) * .5;
        const introDrift = intro === 1 ? 0 : 1 - smooth(.02 + delay * .19, .82 + delay * .18, intro);
        const departure = detach <= 0 ? 0 : smooth(0, .47, detach);
        const looseX = sourceX + (14 + grain.lateral * 12 + group.side * 10) * room * introDrift +
          departure * (44 + group.depth * 22 + grain.lateral * 30) * room;
        const looseY = sourceY + (-12 + grain.along * 32) * room * introDrift +
          departure * (31 + group.depth * 23 + grain.along * 30) * room;
        let x = looseX;
        let y = looseY;
        let scale = 1 - smooth(.015, .24, detach);
        if (atFinish) {
          const targetU = capsuleX(grain, to);
          const remaining = targetU - (seam - capsuleX({u: 0, v}, to));
          if (remaining <= 0 || remaining >= .32) continue;
          const distance = smooth(0, .32, remaining);
          x = to.left + targetU * to.width + distance * (12 + delay * 23);
          y = to.top - scroll + v * to.height + distance * (grain.along * 17 - 7);
          scale = (1 - distance) * smooth(.40, .56, arrival);
          if (onButtonFace(x, y, to, scroll, 0, seam, 0)) continue;
        }
        if (narrow) scale *= .85;
        if (scale < .05) continue;
        if (x < 2 || x > width - 2 || y < -3 || y > height + 3 || !clearOfContent(x, y, scroll)) continue;
        if (focusBox && x > focusBox.left - 40 && x < focusBox.right + 40 &&
            y + scroll > focusBox.top - 32 && y + scroll < focusBox.bottom + 32) continue;
        drawGrain(x, y, grain, scale, 0);
      }
      pen.fill();
    }

    if (intro < 1 || arrival !== Number(assembling)) schedule();
  }

  function schedule() {
    if (!frame && ready && !failed && !document.hidden && !motion.matches) {
      frame = requestAnimationFrame(now => {
        try {
          render(now);
        } catch (error) {
          failed = true;
          reset();
          console.warn('Download particles could not render.', error);
        }
      });
    }
  }

  function reset() {
    cancelAnimationFrame(frame);
    frame = 0;
    for (const button of buttons) setMask(button, 0, 1, 0);
    canvas.remove();
    dirty = true;
    previousTime = undefined;
    introStart = undefined;
  }

  function updateLayout() {
    dirty = true;
    schedule();
  }

  function applyMotionPreference() {
    if (motion.matches || failed) {
      allowIntro = false;
      reset();
    } else if (ready) {
      if (!canvas.isConnected) document.body.append(canvas);
      updateLayout();
    }
  }

  canvas.addEventListener('contextlost', event => {
    event.preventDefault();
    failed = true;
    reset();
  });
  canvas.addEventListener('contextrestored', () => {
    failed = false;
    applyMotionPreference();
  });
  window.addEventListener('pageshow', event => {
    if (event.persisted) {
      allowIntro = false;
      introStart = undefined;
    }
    ready = true;
    previousTime = undefined;
    applyMotionPreference();
  });
  window.addEventListener('scroll', schedule, {passive: true});
  window.addEventListener('resize', updateLayout);
  window.visualViewport?.addEventListener('resize', updateLayout);
  window.addEventListener('hashchange', schedule);
  document.addEventListener('visibilitychange', () => {
    if (document.hidden) {
      cancelAnimationFrame(frame);
      frame = 0;
      previousTime = undefined;
    } else {
      previousTime = undefined;
      schedule();
    }
  });
  document.addEventListener('focusin', schedule);
  document.addEventListener('focusout', schedule);
  motion.addEventListener('change', applyMotionPreference);
  const resizeObserver = new ResizeObserver(updateLayout);
  for (const element of [document.body, demo, recording, ...buttons]) resizeObserver.observe(element);
})();
