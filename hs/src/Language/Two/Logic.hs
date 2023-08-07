module Language.Two.Logic 
    ( Logic (..) )
where

import Language.Two.TypeClasses
    ( Searchable (..) )


class (Searchable m , MonadFail m) => Logic m where
    any :: m a -> m a -> m a
    one :: m a -> m a -> m a