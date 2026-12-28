//! Throwaway experiment: edit `.git/config` once through `gix`, either directly or by deleting a branch.
fn main() -> gix::Result<()> {
    let mut args = std::env::args().skip(1);
    let (mode, path) = (args.next().expect("mode"), args.next().expect("repository"));
    let mut repo = gix::open(path)?;
    let start = std::time::Instant::now();
    match mode.as_str() {
        "edit" => {
            let mut file = repo.config_file_mut(repo.common_dir().join("config"))?;
            file.set_raw_value("gitbutler.target", "refs/remotes/origin/main")?;
            file.commit()?;
        }
        "delete-branch" => {
            let name: gix::refs::FullName = "refs/heads/topic".try_into().expect("valid name");
            repo.delete_local_branches([name])?;
        }
        _ => panic!("unknown mode"),
    }
    eprintln!("{mode} took {:?}", start.elapsed());
    Ok(())
}
