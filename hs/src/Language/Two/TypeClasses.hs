module Language.Two.TypeClasses
    ( Mixed (..)
    , Partitioned (..)
    , Representable (..)
    , Searchable (..) )
where

import Data.Foldable
    ( toList )       

import qualified Data.List as List

import qualified Data.Sequence as Sequence
import Data.Sequence
    (Seq (..))


class Partitioned f where
    partitions :: f a -> [(f a, f a)]
    
    
instance Partitioned [] where
    partitions :: [a] -> [([a], [a])]
    partitions xs = zip (List.inits xs) (List.tails xs)


instance Partitioned Seq where
    partitions :: Seq a -> [(Seq a, Seq a)]
    partitions xs = toList $ Sequence.zip (Sequence.inits xs) (Sequence.tails xs)


class Representable a where
    repr :: a -> String


class Searchable f where
    search :: (b -> f a) -> [b] -> f a
    

class Mixed f where
    mix :: f a -> f a -> f a


instance Mixed [] where
    mix :: [a] -> [a] -> [a]
    mix xs [] = xs
    mix [] ys = ys
    mix (x:xs) (y:ys) = x : y : mix xs ys


instance Mixed Seq where
    mix :: Seq a -> Seq a -> Seq a
    mix xs Empty = xs
    mix Empty ys = ys
    mix (x:<|xs) (y:<|ys) = x :<| y :<| mix xs ys
    

instance Searchable [] where
    search :: (b -> [a]) -> [b] -> [a]
    search = foldMap
    