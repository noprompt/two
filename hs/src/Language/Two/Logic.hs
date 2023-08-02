module Language.Two.Logic 
    ( Logic (..) )
where


class MonadFail m => Logic m where
    any :: m a -> m a -> m a
    one :: m a -> m a -> m a