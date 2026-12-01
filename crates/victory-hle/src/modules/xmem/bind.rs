use super::*;

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Open,
    Replace,
    Close,
    Empty,
}

fn mode(physical: &Physical, op: &Op) -> Mode {
    match (physical.views.contains_key(&op.at), op.slice.is_some()) {
        (true, true) => Mode::Replace,
        (true, false) => Mode::Close,
        (false, true) => Mode::Open,
        (false, false) => Mode::Empty,
    }
}

fn compatible(first: &Op, next: &Op, n: usize) -> bool {
    first.at.checked_add(n * PAGE) == Some(next.at)
        && match (&first.slice, &next.slice) {
            (Some(a), Some(b)) => {
                Arc::ptr_eq(&a.section, &b.section) && a.index.checked_add(n) == Some(b.index)
            }
            (None, None) => true,
            _ => false,
        }
}

fn restore_pages(physical: &mut Physical, pages: &[(usize, Slice)]) -> bool {
    let mut ok = true;
    for (at, slice) in pages {
        if slice.section.map_page(*at, slice.index) {
            physical.views.insert(*at, slice.clone());
        } else {
            tracing::error!(
                at = format_args!("{at:#x}"),
                page = slice.index,
                error = %std::io::Error::last_os_error(),
                "NVIDIA copy backend: failed to restore a previous XMem page after a remap failure"
            );
            ok = false;
        }
    }
    ok
}

fn record_views(physical: &Physical, ops: &[Op], base: usize, len: usize) {
    victory_gpu::title_memory_remapped(base, len);
    for op in ops {
        let Some(slice) = physical.views.get(&op.at) else {
            continue;
        };
        victory_gpu::title_memory_view(
            op.at,
            PAGE,
            slice.section.handle as usize,
            (slice.index * PAGE) as u64,
        );
    }
}

fn run(physical: &mut Physical, ops: &[Op], mode: Mode) -> bool {
    if mode == Mode::Empty {
        return true;
    }
    let base = ops[0].at;
    let len = ops.len() * PAGE;
    if mode != Mode::Open {
        victory_gpu::title_memory_unmapping(base, len);
    }

    let Some(first) = &ops[0].slice else {
        // NVIDIA's copy backend maps the same pagefile section into each
        // title address. Return every view to its placeholder independently;
        // a close may cover pages from several physical sections.
        let copy_backed = ops.iter().any(|op| {
            physical
                .views
                .get(&op.at)
                .is_some_and(|slice| slice.section.host.is_some())
        });
        if copy_backed {
            let mut removed: Vec<(usize, Slice)> = Vec::with_capacity(ops.len());
            for op in ops {
                let Some(slice) = physical.views.get(&op.at).cloned() else {
                    continue;
                };
                if slice.section.host.is_none() || !slice.section.unmap_page(op.at) {
                    tracing::warn!(
                        at = format_args!("{:#x}", op.at),
                        error = %std::io::Error::last_os_error(),
                        "NVIDIA copy backend: could not close a physical page; restoring earlier pages in this close"
                    );
                    restore_pages(physical, &removed);
                    record_views(physical, ops, base, len);
                    return false;
                }
                physical.views.remove(&op.at);
                removed.push((op.at, slice));
            }
            return true;
        }

        let Some(gone) = victory_gpu::um::lazy::unbind(base, len) else {
            return false;
        };
        for op in ops {
            physical.views.remove(&op.at);
        }
        return gone;
    };

    first.section.settle(base);
    if first.section.host.is_some() {
        // Keep the old slices until every new MapViewOfFile3 succeeds.
        // A failed replacement must not leave the title with unmapped pages.
        let mut replaced: Vec<(usize, Slice)> = Vec::with_capacity(ops.len());
        if mode == Mode::Replace {
            for op in ops {
                let Some(old) = physical.views.get(&op.at).cloned() else {
                    continue;
                };
                if !old.section.unmap_page(op.at) {
                    tracing::warn!(
                        at = format_args!("{:#x}", op.at),
                        error = %std::io::Error::last_os_error(),
                        "NVIDIA copy backend: could not unmap the previous physical page"
                    );
                    restore_pages(physical, &replaced);
                    record_views(physical, ops, base, len);
                    return false;
                }
                physical.views.remove(&op.at);
                replaced.push((op.at, old));
            }
        }

        let mut mapped: Vec<(usize, Slice)> = Vec::with_capacity(ops.len());
        for op in ops {
            let slice = op.slice.as_ref().unwrap();
            if !slice.section.map_page(op.at, slice.index) {
                let mut rollback_ok = true;
                for (at, new_slice) in mapped.iter().rev() {
                    if !new_slice.section.unmap_page(*at) {
                        tracing::error!(
                            at = format_args!("{at:#x}"),
                            error = %std::io::Error::last_os_error(),
                            "NVIDIA copy backend: failed to unmap a newly mapped page during rollback"
                        );
                        physical.views.insert(*at, new_slice.clone());
                        rollback_ok = false;
                    }
                }
                rollback_ok &= restore_pages(physical, &replaced);
                record_views(physical, ops, base, len);
                if !rollback_ok {
                    tracing::error!(
                        at = format_args!("{base:#x}"),
                        pages = ops.len(),
                        "NVIDIA copy backend: XMem remap rollback was incomplete"
                    );
                }
                return false;
            }
            mapped.push((op.at, slice.clone()));
        }
        for (at, slice) in mapped {
            physical.views.insert(at, slice);
        }
        record_views(physical, ops, base, len);
        return true;
    }

    let Some(id) = first.section.um else {
        return false;
    };
    match victory_gpu::um::lazy::bind(id, (first.index * PAGE) as u64, len, base) {
        Some(true) => {}
        _ => return false,
    }
    for op in ops {
        let s = op.slice.as_ref().unwrap();
        physical.views.insert(op.at, s.clone());
    }
    victory_gpu::title_memory_remapped(base, len);
    for op in ops {
        let s = op.slice.as_ref().unwrap();
        victory_gpu::title_memory_view(
            op.at,
            PAGE,
            s.section.handle as usize,
            (s.index * PAGE) as u64,
        );
    }
    static CALLS: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];
    let pages = CALLS[0].fetch_add(ops.len() as u64, Ordering::Relaxed) + ops.len() as u64;
    if mode == Mode::Replace {
        CALLS[2].fetch_add(ops.len() as u64, Ordering::Relaxed);
    }
    let runs = CALLS[1].fetch_add(1, Ordering::Relaxed) + 1;
    if runs.is_power_of_two() {
        tracing::info!(
            pages,
            runs,
            replacements = CALLS[2].load(Ordering::Relaxed),
            "lazy page binding runs"
        );
    }
    true
}
pub(super) fn apply(physical: &mut Physical, ops: Vec<Op>) -> bool {
    let mut ops = ops.into_iter().peekable();
    let mut ok = true;
    while let Some(first) = ops.next() {
        let kind = mode(physical, &first);
        let mut group = vec![first];
        while ops
            .peek()
            .is_some_and(|p| mode(physical, p) == kind && compatible(&group[0], p, group.len()))
        {
            group.push(ops.next().unwrap());
        }
        if !run(physical, &group, kind) {
            tracing::warn!(
                at = format_args!("{:#x}", group[0].at),
                pages = group.len(),
                "the driver did not map pages in the table"
            );
            ok = false;
        }
    }
    ok
}
