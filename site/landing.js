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

  // Motion inspired by Lucian UX/UI Prompt #039 · MIT (c) 2026 Seokwoooo.
  const pill = document.createElement('span');
  pill.className = 'clip-pill';
  pill.setAttribute('aria-hidden', 'true');
  controls.prepend(pill);
  for (const button of buttons) {
    const label = document.createElement('span');
    label.textContent = button.textContent;
    button.replaceChildren(label);
  }

  function positionPill(animate = false) {
    const button = buttons[current];
    const start = pill.getBoundingClientRect();
    const parent = controls.getBoundingClientRect();
    const x = button.offsetLeft;
    const y = button.offsetTop;
    const width = button.offsetWidth;
    pill.getAnimations().forEach(animation => animation.cancel());
    Object.assign(pill.style, {
      left: x + 'px', top: y + 'px', width: width + 'px', height: button.offsetHeight + 'px',
    });
    controls.classList.add('has-pill');
    if (!animate || reducedMotion.matches || !start.width) return;
    const left = start.left - parent.left;
    const top = start.top - parent.top;
    const middle = (left + x) / 2;
    const stretch = Math.min(28, Math.abs(x - left) * .22);
    const midWidth = (start.width + width) / 2 + stretch;
    pill.animate([
      {left: left + 'px', top: top + 'px', width: start.width + 'px'},
      {left: (middle - stretch / 2) + 'px', top: (top + y) / 2 + 'px', width: midWidth + 'px', offset: .48},
      {left: x + 'px', top: y + 'px', width: width + 'px'},
    ], {duration: 490, easing: 'cubic-bezier(.22,.82,.22,1)'});
  }

  positionPill();
  const pillLayout = new ResizeObserver(() => positionPill());
  for (const element of [controls, ...buttons]) pillLayout.observe(element);
  reducedMotion.addEventListener('change', () => positionPill());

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
    const moved = current !== index;
    current = index;
    if (moved) positionPill(true);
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
