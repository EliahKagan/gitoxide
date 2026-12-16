use gix_error::{ErrorExt, Result, ResultExt, message};
use notify::EventKind as Kind;

use crate::{Event, EventKind, Loss, PathKind, Watch, queue};

/// Tests choose `W` to exercise each watcher that `RecommendedWatcher` may select.
pub(crate) struct Backend<W = notify::RecommendedWatcher> {
    watcher: W,
    watches: Vec<Watch>,
}

impl<W: notify::Watcher> Backend<W> {
    pub(crate) fn synchronize_at(
        &mut self,
        _: &std::path::Path,
        _: std::time::Instant,
        _: u64,
    ) -> std::result::Result<crate::Fence, crate::SynchronizeError> {
        Err(crate::SynchronizeError::Unsupported)
    }

    pub(crate) fn new(watches: &[Watch], sender: queue::Sender, _options: crate::Options) -> Result<Self> {
        // kqueue publishes creates before installing descendant watches and cannot pair renames.
        // `notify`'s inotify also publishes creates first, but pairs renames and reports the
        // subdirectories it finds while installing the new watches.
        let repair_topology = W::kind() == notify::WatcherKind::Kqueue;
        let watcher = W::new(
            move |event| receive(&sender, event, repair_topology),
            notify::Config::default(),
        )
        .or_raise(|| message("could not create filesystem notification backend"))?;
        let mut out = Self {
            watcher,
            watches: Vec::new(),
        };
        out.replace(watches)?;
        Ok(out)
    }

    pub(crate) fn replace(&mut self, watches: &[Watch]) -> Result {
        // Resolve aliases so native registrations and emitted paths use the same spelling.
        let mut paths = std::collections::BTreeMap::new();
        for watch in watches {
            let path = watch
                .path
                .canonicalize()
                .or_raise(|| message!("could not resolve watched path {}", watch.path.display()))?;
            paths
                .entry(path)
                .and_modify(|recursive| *recursive |= watch.recursive)
                .or_insert(watch.recursive);
        }
        let watches: Vec<_> = paths
            .iter()
            .filter(|(path, _)| !path.ancestors().skip(1).any(|parent| paths.get(parent) == Some(&true)))
            .map(|(path, recursive)| Watch {
                path: path.clone(),
                recursive: *recursive,
            })
            .collect();
        for watch in &self.watches {
            if watches.binary_search(watch).is_err() {
                match self.watcher.unwatch(&watch.path) {
                    Err(error) if matches!(error.kind, notify::ErrorKind::WatchNotFound) => {}
                    result => result.or_raise(|| message!("could not stop watching {}", watch.path.display()))?,
                }
            }
        }
        for watch in &watches {
            if self.watches.binary_search(watch).is_ok() {
                continue;
            }
            self.watcher
                .watch(
                    &watch.path,
                    if watch.recursive {
                        notify::RecursiveMode::Recursive
                    } else {
                        notify::RecursiveMode::NonRecursive
                    },
                )
                .or_raise(|| message!("could not watch {}", watch.path.display()))?;
        }
        self.watches = watches;
        Ok(())
    }
}

fn receive(sender: &queue::Sender, event: notify::Result<notify::Event>, repair_topology: bool) {
    match event {
        Ok(event) => {
            // Loss flags are meaningful even on events whose paths or access kind we ignore.
            let repair = repair_topology
                && matches!(
                    event.kind,
                    Kind::Create(_) | Kind::Remove(_) | Kind::Modify(notify::event::ModifyKind::Name(_))
                );
            let loss = (event.need_rescan() || repair).then_some(Loss::Rescan);
            let error = repair.then(|| {
                gix_error::conflict("filesystem notification topology changed; re-register compatibility watches")
                    .raise()
            });
            if let Some(event) = translate(event) {
                if event.paths.is_empty() {
                    sender.publish(Vec::new(), Some(loss.unwrap_or(Loss::Rescan)), error);
                } else {
                    sender.publish(vec![event], loss, error);
                }
            } else if loss.is_some() {
                sender.publish(Vec::new(), loss, error);
            }
        }
        Err(error) => sender.publish(
            Vec::new(),
            Some(Loss::BackendError),
            Some(error.and_raise(message("filesystem notification backend failed").conflict())),
        ),
    }
}

fn translate(event: notify::Event) -> Option<Event> {
    use notify::event::{AccessKind, AccessMode, CreateKind, ModifyKind, RemoveKind};

    let (kind, path_kind) = match event.kind {
        Kind::Access(AccessKind::Close(AccessMode::Write)) => (EventKind::Modify, PathKind::Any),
        Kind::Access(_) => return None,
        Kind::Create(kind) => (
            EventKind::Create,
            match kind {
                CreateKind::File => PathKind::File,
                CreateKind::Folder => PathKind::Directory,
                _ => PathKind::Any,
            },
        ),
        Kind::Remove(kind) => (
            EventKind::Remove,
            match kind {
                RemoveKind::File => PathKind::File,
                RemoveKind::Folder => PathKind::Directory,
                _ => PathKind::Any,
            },
        ),
        Kind::Modify(ModifyKind::Name(_)) => (EventKind::Rename, PathKind::Any),
        Kind::Modify(_) => (EventKind::Modify, PathKind::Any),
        _ => (EventKind::Any, PathKind::Any),
    };
    Some(Event {
        paths: event.paths,
        kind,
        path_kind,
    })
}

#[cfg(test)]
mod tests;
