// The landing page's motion (templates/landing.html): the hero's headline and video control, and
// the scenes the reader scrubs by scrolling. The page renders every scene finished, so without
// this, or with reduced motion, each shows its end state. A module, so deferred. Styles are set
// through the CSSOM (el.style), which the CSP allows; the markup carries no style attributes.

// Shared by every block below.
const reducedMotion = window.matchMedia('(prefers-reduced-motion: reduce)')
const clamp = (n) => Math.min(1, Math.max(0, n))
const lerp = (from, to, t) => from + (to - from) * t

// Runs `update` now, then at most once a frame while the page scrolls or resizes. `onResize`
// runs first on a resize, for measurements that only change with the layout.
const onScrollFrame = (update, onResize) => {
  let ticking = false
  const frame = () => {
    ticking = false
    update()
  }
  const request = () => {
    if (ticking) return
    ticking = true
    requestAnimationFrame(frame)
  }
  window.addEventListener('scroll', request, { passive: true })
  window.addEventListener('resize', () => {
    onResize?.()
    request()
  })
  update()
}

// How far an element's top has moved from `start` to `end` down the viewport (each a fraction
// of its height), from 0 to 1.
const scrollProgress = (el, start, end) => {
  const from = window.innerHeight * start
  const to = window.innerHeight * end
  return clamp((from - el.getBoundingClientRect().top) / (from - to))
}

const environmentHeadline = document.querySelector('[data-environment-headline]')

if (environmentHeadline) {
  // "It’s your" holds still, so every line is a whole sentence; only the acronym and the word
  // it stands for change. The last line is the one it settles on.
  const acronym = environmentHeadline.querySelector('[data-environment-acronym]')
  const descriptor = environmentHeadline.querySelector('[data-environment-descriptor]')
  const changingParts = [acronym, descriptor]
  const environments = [
    { acronym: 'IDE', descriptor: 'Integrated' },
    { acronym: 'ADE', descriptor: 'Agent' },
    { acronym: 'TDE', descriptor: 'Terminal' },
    { acronym: 'EDE', descriptor: 'Everything' },
  ]
  let environmentIndex = 0
  let isVisible = true
  let timer

  const setEnvironment = ({ acronym: nextAcronym, descriptor: nextDescriptor }) => {
    acronym.textContent = nextAcronym
    descriptor.textContent = nextDescriptor
  }

  // A reader who has asked for less motion gets the line the rotation settles on, straight away,
  // rather than the first one held forever.
  if (reducedMotion.matches) {
    environmentIndex = environments.length - 1
    setEnvironment(environments[environmentIndex])
  }

  const animateParts = (keyframes, options) => Promise.all(
    changingParts.map((part) => part.animate(keyframes, options).finished),
  )

  // One pass, then it settles on the last line, the punchline, rather than cycling forever. Each
  // word holds for HOLD, then swaps in 480ms: three swaps finish inside five seconds, so the
  // motion stops on its own before WCAG 2.2.2 would ask for a pause control.
  const HOLD = 1100
  const settled = () => environmentIndex === environments.length - 1

  const scheduleNextEnvironment = () => {
    window.clearTimeout(timer)
    if (settled() || reducedMotion.matches || document.hidden || !isVisible) return

    timer = window.setTimeout(async () => {
      await animateParts([
        { opacity: 1, filter: 'blur(0)', transform: 'translateY(0)' },
        { opacity: 0, filter: 'blur(7px)', transform: 'translateY(-0.14em)' },
      ], { duration: 160, easing: 'cubic-bezier(0.4, 0, 1, 1)', fill: 'forwards' })

      environmentIndex = (environmentIndex + 1) % environments.length
      setEnvironment(environments[environmentIndex])

      await animateParts([
        { opacity: 0, filter: 'blur(7px)', transform: 'translateY(0.14em)' },
        { opacity: 1, filter: 'blur(0)', transform: 'translateY(0)' },
      ], { duration: 320, easing: 'cubic-bezier(0.16, 1, 0.3, 1)', fill: 'forwards' })

      scheduleNextEnvironment()
    }, HOLD)
  }

  const visibilityObserver = new IntersectionObserver(([entry]) => {
    isVisible = entry.isIntersecting
    scheduleNextEnvironment()
  })

  visibilityObserver.observe(environmentHeadline)
  document.addEventListener('visibilitychange', scheduleNextEnvironment)
  reducedMotion.addEventListener('change', scheduleNextEnvironment)
  scheduleNextEnvironment()
}

const proofVideo = document.querySelector('.proof-video')
const videoToggle = document.querySelector('[data-video-toggle]')

if (proofVideo) {
  // A press wins over the preference until the preference itself changes.
  let choice = null

  const shouldPlay = () => choice ? choice === 'play' : !reducedMotion.matches

  const syncVideo = () => {
    if (shouldPlay()) {
      proofVideo.play().catch(() => {})
    } else {
      proofVideo.removeAttribute('autoplay')
      proofVideo.pause()
    }
  }

  const syncToggle = () => {
    if (!videoToggle) return
    const label = proofVideo.paused ? 'Play video' : 'Pause video'
    videoToggle.dataset.state = proofVideo.paused ? 'paused' : 'playing'
    videoToggle.setAttribute('aria-label', label)
    videoToggle.title = label
  }

  videoToggle?.addEventListener('click', () => {
    choice = proofVideo.paused ? 'play' : 'pause'
    syncVideo()
  })
  proofVideo.addEventListener('play', syncToggle)
  proofVideo.addEventListener('pause', syncToggle)
  reducedMotion.addEventListener('change', () => {
    choice = null
    syncVideo()
  })

  syncVideo()
  syncToggle()
}

// The splits illustration (`.splits`, its steps in `data-splits`). The page renders it finished; here,
// unless the reader has asked for less motion, it goes live: the stage holds under the header
// while the reader scrolls, the window grows a little as it arrives, and the workrooms and
// their splits build up one step at a time (and unbuild on the way back). Steps come from the
// page (SPLIT_STEPS).
const splits = document.querySelector('[data-splits]')

if (splits && !reducedMotion.matches) {
  const steps = JSON.parse(splits.dataset.splits)
  const stage = splits.querySelector('.splits-stage')
  const win = splits.querySelector('.splits-window')
  const layout = splits.querySelector('.splits-layout')
  const head = splits.querySelector('.scene-head')
  const slots = [...splits.querySelectorAll('[data-slot]')]
  const panes = [...splits.querySelectorAll('[data-pane]')]
  const header = document.querySelector('.site-header')
  const narrow = window.matchMedia('(max-width: 48rem)')
  const easeOut = (t) => 1 - (1 - t) ** 3
  let shown = -1
  // The window's full size, measured with the tuck on load and resize; scrolling never changes it.
  let size

  const showStep = (step) => {
    if (step === shown) return
    shown = step
    const on = new Set(steps.slice(0, step + 1).flatMap((s) => s.on))
    slots.forEach((slot) => slot.classList.toggle('is-on', on.has(slot.dataset.slot)))
    panes.forEach((pane) => pane.classList.toggle('is-focus', pane.dataset.pane === steps[step].focus))
  }

  // The heading and the gap under it: the room above the window.
  const headRoom = () => head.offsetHeight + (parseFloat(getComputedStyle(layout).rowGap) || 0)

  // The size the window grows to: the full width of its column (.splits-layout's width), and
  // as tall as fits under the heading with a little room to spare, at most 16:10; taller
  // than wide on a phone, where a 16:10 window would be a thin strip.
  const targetSize = () => {
    const room = (stage.clientHeight - headRoom()) * 0.94
    const across = layout.clientWidth
    if (narrow.matches) return { width: across, height: Math.min(room * 0.9, across * 1.15) }
    return { width: across, height: Math.min(room, across / 1.6) }
  }

  // Pull the track in by the empty space above and below the heading and window at their full
  // size, so they arrive right under the row before instead of half a screen below it, and what
  // follows (the end of the band) comes straight after them. Measured on load and resize only:
  // changing it while scrolling would move the page under the reader.
  const tuck = () => {
    size = targetSize()
    const full = headRoom() + size.height
    const keep = parseFloat(getComputedStyle(document.documentElement).fontSize) * 1.5
    const space = Math.max(0, (stage.clientHeight - full) / 2 - keep)
    splits.style.marginTop = `${-space}px`
    splits.style.marginBottom = `${-space}px`
  }

  const update = () => {
    // Every read comes before the writes, so a frame never forces a second layout.
    const rect = splits.getBoundingClientRect()
    const top = header?.offsetHeight ?? 0
    const travel = rect.height - stage.offsetHeight

    // Growing: from entering the viewport to reaching the header.
    // From 80% of its size to all of it, so the growth is felt without leaving a gap.
    const grow = 0.8 + 0.2 * easeOut(clamp((window.innerHeight - rect.top) / (window.innerHeight - top)))
    win.style.width = `${size.width * grow}px`
    win.style.height = `${size.height * grow}px`

    // Splitting: across the time the stage is held under the header.
    const progress = clamp((top - rect.top) / travel)
    showStep(Math.min(steps.length - 1, Math.floor(progress * steps.length)))
  }

  splits.classList.add('is-live')
  showStep(0)
  tuck()
  onScrollFrame(update, tuck)
}

// "A fresh copy for every task": the project's workrooms play out as the reader scrolls the
// card up the screen, and back as they scroll down. From the card's top reaching the middle of
// the screen to it nearing the top, the rows arrive one after another, the "New workroom" row
// lights up, and a new workroom appears and takes the yellow. The page renders the finished
// list; under reduced motion (or without JavaScript) that is all there is.
const workroomsMock = document.querySelector('[data-workrooms-mock]')

if (workroomsMock && !reducedMotion.matches) {
  const added = workroomsMock.querySelector('.wm-added')
  const newRow = workroomsMock.querySelector('.wm-new')
  const before = workroomsMock.querySelector(`[data-name="${workroomsMock.dataset.focusBefore}"]`)
  const arriving = [...workroomsMock.querySelectorAll('.wm-row:not(.wm-root)')]
    .filter((row) => row !== added)
  const ADD_AT = 0.85
  let last

  // Hold the finished size, so nothing below moves as rows come and go.
  workroomsMock.style.minHeight = `${workroomsMock.offsetHeight}px`
  workroomsMock.classList.add('is-scrubbing')

  const update = () => {
    const progress = scrollProgress(workroomsMock, 0.5, 0.15)
    if (progress === last) return
    last = progress

    // Each arriving row fades and rises over its own slice of the scroll, one after another.
    // They start faint rather than gone, so the card never reads as empty while it waits.
    arriving.forEach((row, index) => {
      const local = clamp((progress - index * 0.12) / 0.18)
      row.style.opacity = 0.35 + 0.65 * local
      row.style.transform = `translateY(${(1 - local) * 8}px)`
    })

    newRow.classList.toggle('is-lit', progress >= 0.7 && progress < ADD_AT)

    const isAdded = progress >= ADD_AT
    added.classList.toggle('is-hidden', !isAdded)
    added.classList.toggle('is-focus', isAdded)
    before?.classList.toggle('is-focus', !isAdded)
  }

  onScrollFrame(update)
}

// "See how much agent time you have left": time runs forward as the reader scrolls the card up
// the screen, from its top at the middle to 30% down (finishing sooner than the workrooms, so
// a reader passing at a normal pace sees the deficit that makes the point), and back as they
// scroll down. Usage
// climbs, the time to reset counts down, and each pace marker follows the share of its window
// gone, so the session overtakes its pace and turns to a deficit. The page renders the end;
// under reduced motion (or without JavaScript) that is all there is.
const usageMock = document.querySelector('[data-usage-mock]')

if (usageMock && !reducedMotion.matches) {
  const meters = JSON.parse(usageMock.dataset.usageMock)
  let last

  // 33m, 2h, 1h 35m, 4d 6h: as the app words the time to reset, and as the page renders it.
  const duration = (minutes) => {
    if (minutes >= 1440) return `${Math.floor(minutes / 1440)}d ${Math.floor((minutes % 1440) / 60)}h`
    if (minutes >= 60) return `${Math.floor(minutes / 60)}h${minutes % 60 ? ` ${minutes % 60}m` : ''}`
    return `${minutes}m`
  }

  const parts = meters.map((meter) => {
    const el = usageMock.querySelector(`.um-meter[data-meter="${meter.key}"]`)
    return {
      meter,
      el,
      used: el.querySelector('.um-used'),
      reset: el.querySelector('.um-reset'),
      fill: el.querySelector('.um-fill'),
      pace: el.querySelector('.um-pace'),
      delta: el.querySelector('.um-delta'),
      outlook: el.querySelector('.um-outlook'),
      footUsed: usageMock.querySelector(`.um-foot-used[data-meter="${meter.key}"]`),
      footDelta: usageMock.querySelector(`.um-foot-delta[data-meter="${meter.key}"]`)
    }
  })

  const update = () => {
    const t = scrollProgress(usageMock, 0.5, 0.3)
    if (t === last) return
    last = t

    parts.forEach((part) => {
      const { meter } = part
      const used = Math.round(lerp(...meter.used, t))
      const reset = Math.round(lerp(...meter.reset, t))
      const pace = Math.round(((meter.window - reset) * 100) / meter.window)
      const deficit = used > pace
      const delta = Math.abs(used - pace)

      part.el.dataset.state = deficit ? 'deficit' : 'reserve'
      part.used.textContent = used
      part.reset.textContent = `Resets in ${duration(reset)}`
      part.fill.setAttribute('width', used)
      part.pace.setAttribute('x', pace - 0.6)
      part.delta.textContent = `${delta}% in ${deficit ? 'deficit' : 'reserve'}`
      part.outlook.textContent = deficit ? 'May run out before reset' : 'Lasts until reset'
      if (part.footUsed) part.footUsed.textContent = `${used}%`
      if (part.footDelta) part.footDelta.textContent = deficit ? ` (+${delta}%)` : ''
    })
  }

  onScrollFrame(update)
}

// "Hundreds of themes, a keystroke away": the first beat of the themes video, scrubbed by the
// scroll. Real themes' swatches burst out of the middle while a count runs up to the number
// the app bundles; a dozen fly to their places as the tiles of the Settings ▸ Themes window,
// which resolves around them, and the rest settle into the field scattered behind it. Every
// frame is a function of one progress value, so it plays forwards as the reader scrolls down
// and back as they scroll up. The timings, easings and the swatches' spiral are the video's own
// (WorkroomThemes.swift, sceneHook), on its clock: TIMELINE seconds of it span the scroll. The
// page renders the end, the window and the field at rest; under reduced motion (or without
// JavaScript) that is all there is.
const themesTrack = document.querySelector('.themes')

if (themesTrack && !reducedMotion.matches) {
  const TIMELINE = 2.4
  // How much of the clock plays as the scene scrolls up to the header, from its top entering
  // the foot of the screen, so the burst is under way as it arrives; the rest plays while the
  // stage holds there.
  const APPROACH = 0.55
  const stage = themesTrack.querySelector('.themes-stage')
  const mock = themesTrack.querySelector('.themes-mock')
  const field = themesTrack.querySelector('.tm-field')
  const shadow = mock.querySelector('.tm-shadow')
  const head = stage.querySelector('.scene-head')
  const count = mock.querySelector('.tm-count')
  const number = count.querySelector('.tm-count-number')
  const letters = [...count.querySelectorAll('.tm-count-label span')]
  const total = Number(number.textContent)
  const flakes = [...field.querySelectorAll('.tm-fs')].map((el) => ({
    el,
    spot: el.closest('svg'),
    index: Number(el.dataset.i),
    depth: Number(el.dataset.d),
  }))

  const progressOf = (t, start, length) => clamp((t - start) / length)
  const expoOut = (x) => (x >= 1 ? 1 : 1 - 2 ** (-10 * x))
  const expoInOut = (x) => {
    if (x <= 0) return 0
    if (x >= 1) return 1
    return x < 0.5 ? 2 ** (20 * x - 10) / 2 : (2 - 2 ** (-20 * x + 10)) / 2
  }
  const expoIn = (x) => (x <= 0 ? 0 : 2 ** (10 * (x - 1)))
  // A damped spring from 0 to 1 that overshoots a little; x is normalised time (1 is settled).
  const spring = (x, bounce = 1) => {
    if (x <= 0) return 0
    if (x >= 1.4) return 1
    return 1 - Math.exp(-7.5 * x) * Math.cos((10 + 6 * bounce) * x)
  }

  // The same scatter on every load: a small seeded generator gives each swatch its delay, its
  // tilt and the way it drifts during the burst.
  const random = (seed) => {
    let s = seed + 0x6d2b79f5
    return () => {
      s = Math.imul(s ^ (s >>> 15), s | 1) + 0x6d2b79f5
      let r = Math.imul(s ^ (s >>> 7), s | 61) ^ s
      r = (r + Math.imul(r ^ (r >>> 13), r | 1)) ^ r
      return ((r ^ (r >>> 14)) >>> 0) / 4294967296
    }
  }
  const motion = (index) => {
    const next = random(index + 1)
    return { delay: next() * 0.25, tilt: (next() - 0.5) * 0.9, drift: next() - 0.5 }
  }
  flakes.forEach((flake) => Object.assign(flake, motion(flake.index)))

  // Where a swatch is in the burst at time t, from the middle, in the video's frame (1920 by
  // 1080) scaled to the stage, and how it turns.
  const burstAt = (t, index, depth, drift, tilt) => {
    const spread = expoOut(progressOf(t, 0, 1.1))
    const angle = index * 2.39996 + t * 0.25 * (depth - 0.4)
    const distance = (180 + Math.sqrt(index) * 105) * spread * depth
    return {
      x: Math.cos(angle) * distance * 1.25 * geometry.sx,
      y: Math.sin(angle) * distance * 0.8 * geometry.sy,
      rotate: tilt + t * 0.3 * drift,
    }
  }

  themesTrack.classList.add('is-live')

  let geometry
  let settings
  let last

  // Layout, measured on load and resize only.
  const measure = () => {
    // The pane on screen: the wide one, or the narrow one on a phone.
    settings = [...mock.querySelectorAll('.tm-settings')].find((svg) => svg.getClientRects().length)
    const view = settings.viewBox.baseVal
    const settingsRect = settings.getBoundingClientRect()
    const scale = settingsRect.width / view.width
    const fieldRect = field.getBoundingClientRect()
    const stageRect = stage.getBoundingClientRect()
    const trackStyle = getComputedStyle(themesTrack)
    const padTop = parseFloat(trackStyle.paddingTop) || 0
    const padBottom = parseFloat(trackStyle.paddingBottom) || 0
    const stickyTop = parseFloat(getComputedStyle(stage).top) || 0
    const travel = themesTrack.clientHeight - padTop - padBottom - stage.offsetHeight
    const pinned = stickyTop - padTop
    // A burst swatch is this big against the window, as in the video (150 wide by a 1400-wide
    // window); a field swatch's own size comes from its CSS scale.
    const swatch = (150 / 1400) * view.width * scale * 1.15
    const restScale = parseFloat(getComputedStyle(field.querySelector('.tm-fs-size')).scale) || 1
    geometry = {
      // The video's frame is the screen: the burst spreads across the field's whole width.
      sx: fieldRect.width / 1920,
      sy: stageRect.height / 1080,
      // The burst comes out of the window's middle, in the field's coordinates (the head above
      // the window puts it below the stage's middle).
      cx: settingsRect.left + settingsRect.width / 2 - fieldRect.left,
      cy: settingsRect.top + settingsRect.height / 2 - fieldRect.top,
      scale,
      view,
      flakeScale: swatch / (150 * restScale),
      // From the stage's top 92% of the way down the screen to it pinning, then most of the
      // way through the hold, so the finished window rests a moment before moving on.
      start: window.innerHeight * 0.92 - padTop,
      pinned,
      end: pinned - travel * 0.85,
    }
    flakes.forEach((flake) => {
      flake.restX = flake.spot.x.baseVal.value
      flake.restY = flake.spot.y.baseVal.value
    })
    geometry.tiles = [...settings.querySelectorAll('.tm-tile')].map((el, n) => ({
      el,
      x: Number(el.dataset.x),
      y: Number(el.dataset.y),
      width: Number(el.dataset.w),
      index: 3 + n * 6,
      ...motion(1000 + n),
    }))
    geometry.frame = settings.querySelector('.tm-frame')
    geometry.washes = [...settings.querySelectorAll('.tm-neutral')]
    geometry.pops = [...settings.querySelectorAll('.tm-pop')]
    last = undefined
  }

  const render = (t, beyond) => {
    const { cx, cy, scale, view, flakeScale } = geometry

    // The field: out of the middle with the burst, then easing to rest. Past the end, a gentle
    // parallax, nearer swatches moving more.
    const settle = expoInOut(progressOf(t, 1.0, 0.9))
    flakes.forEach(({ el, index, depth, delay, tilt, drift, restX, restY }) => {
      const appear = spring(progressOf(t, delay, 0.7), 0.6)
      const burst = burstAt(t, index, depth, drift, tilt)
      const x = lerp(cx + burst.x, restX, settle) - restX
      const y = lerp(cy + burst.y, restY, settle) - restY + beyond * (depth - 0.9) * 90
      const grow = Math.max(0, appear * lerp(flakeScale, 1, settle))
      el.style.opacity = clamp(appear * 4)
      el.style.transform = `translate(${x}px, ${y}px) rotate(${burst.rotate * (1 - settle)}rad) scale(${grow})`
    })

    // The tiles: in the burst like any swatch, then to their places in the grid.
    const land = expoInOut(progressOf(t, 1.05, 0.7))
    geometry.tiles.forEach(({ el, x, y, width, index, delay, tilt, drift }) => {
      const appear = spring(progressOf(t, delay, 0.7), 0.6)
      const burst = burstAt(t, index, 1, drift, tilt)
      const dx = (view.width / 2 + burst.x / scale - x) * (1 - land)
      const dy = (view.height / 2 + burst.y / scale - y) * (1 - land)
      const size = lerp((150 * 1.15 * (view.width / 1400)) / width, 1, land)
      el.style.opacity = clamp(appear * 4)
      el.style.transform = land >= 1
        ? ''
        : `translate(${dx}px, ${dy}px) rotate(${burst.rotate * (1 - land)}rad) scale(${Math.max(0, appear * size)})`
    })

    // The window resolves around the tiles, starting as the count clears so the two never
    // overprint; then the stage's previews take the theme's colours and a star pops on.
    const frameIn = progressOf(t, 1.35, 0.7)
    const frameScale = frameIn >= 1 ? '' : `scale(${0.94 + 0.06 * spring(frameIn, 0.5)})`
    geometry.frame.style.opacity = shadow.style.opacity = expoOut(frameIn)
    geometry.frame.style.transform = shadow.style.transform = frameScale
    const wash = 1 - expoInOut(progressOf(t, 1.85, 0.4))
    geometry.washes.forEach((el) => { el.style.opacity = wash })
    const pop = progressOf(t, 2.05, 0.35)
    geometry.pops.forEach((el) => {
      el.style.opacity = clamp(pop * 4)
      el.style.transform = pop >= 1 ? '' : `scale(${spring(pop, 1.2)})`
    })

    // The head: once the window has formed, never over the burst or the count.
    const headIn = progressOf(t, 1.75, 0.45)
    head.style.opacity = expoOut(headIn)
    head.style.transform = headIn >= 1 ? '' : `translateY(${(1 - expoOut(headIn)) * 12}px)`

    // The count: it pops in and runs up, then blows past the reader as the tiles start to land,
    // fading as it grows, gone before the window's frame shows.
    const leave = progressOf(t, 0.95, 0.4)
    const out = expoIn(leave)
    count.style.visibility = leave >= 1 ? 'hidden' : ''
    // Gone past the reader: nothing in it shows until the scroll comes back.
    if (leave >= 1) return
    const popIn = spring(progressOf(t, 0, 0.6), 0.7)
    number.textContent = Math.round(total * expoOut(progressOf(t, 0.05, 0.85)))
    number.style.transform = `scale(${0.6 + 0.4 * popIn})`
    count.style.opacity = (1 - leave) ** 2 * clamp((t - 0.04) / 0.12)
    count.style.transform = `scale(${1 + out * 2.2})`
    letters.forEach((letter, index) => {
      const p = progressOf(t - 0.3, index * 0.04, 0.55)
      letter.style.opacity = clamp(p * 4)
      letter.style.transform = `translateY(${(1 - spring(p, 0.35)) * 1.05}em)`
    })
  }

  const update = () => {
    const { start, pinned, end } = geometry
    const top = themesTrack.getBoundingClientRect().top
    // Two pieces: the approach plays the first APPROACH seconds, the hold the rest. Past the
    // end, `beyond` runs on a little for the field's parallax.
    const t = top > pinned
      ? APPROACH * clamp((start - top) / (start - pinned))
      : APPROACH + (TIMELINE - APPROACH) * clamp((pinned - top) / (pinned - end))
    const beyond = Math.min(0.6, Math.max(0, (end - top) / window.innerHeight))
    const key = `${t}:${beyond}`
    if (key === last) return
    last = key
    render(t, beyond)
  }

  measure()
  onScrollFrame(update, measure)
}
